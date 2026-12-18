#!/usr/bin/env bash
#
# copilot-review-bot.sh - poll GitHub pull requests and request (or re-request)
# a GitHub Copilot code review when one is due.
#
# One process watches one repository. Every run is a fresh poll of the current state
# of it. There is no webhook receiver and no inbound port, so it runs anywhere with
# outbound HTTPS: a Cloud Run job, a cron entry, a systemd timer.
#
# The decision rules, the prerequisites and the token permissions live in README.md
# in this directory. usage() prints the block below verbatim as --help, so that one
# is both the text and its documentation.
#
# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
#   copilot-review-bot.sh [options]
#
#   -r, --repo owner/name     The one repository to monitor. Required, here or
#                             in ${REPO}. There are no positional arguments.
#       --base BRANCH         Base branch to gate automatic requests on.
#                             Default: the repo's own default branch.
#       --pr N                Only look at this PR number (debugging).
#       --state DIR           Root under which the lock and the head-commit
#                             markers live. Both are kept in an <owner>/<name>
#                             subdirectory of it, so any number of single-repo
#                             processes can share one root. A gs://bucket URL,
#                             with an optional /prefix, keeps them in Cloud
#                             Storage, which is what Cloud Run needs: its local
#                             disk does not survive an execution.
#                             Env: STATE_DIR.
#       --reviewer NAME       Who to request the review from, as a GitHub login.
#                             Default: copilot-pull-request-reviewer[bot], the
#                             Copilot reviewer. A bot keeps the '[bot]' suffix,
#                             a person is bare (monalisa) and a team is
#                             owner/slug (myorg/team-name). Env: REVIEWER.
#       --mention-handle NAME Mention handle without '@'. Default: xrplf-bot.
#       --mention-age DAYS    Ignore mention comments older than this.
#                             Default: 7. Keeps a first run from replying to
#                             years of history.
#       --max-requests N      Stop the run after N review requests. Default:
#                             25. Guards against a storm on day one and
#                             against GitHub's secondary rate limits. The
#                             remaining PRs are left to the next run.
#       --ignore-outdated     Treat outdated (code-has-since-changed) Copilot
#                             threads as if they were resolved.
#       --log-format FMT      json (default: one JSON object per line, which
#                             Cloud Logging parses into jsonPayload) or text
#                             (logfmt, for reading in a terminal).
#   -n, --dry-run             Report what would happen; change nothing on GitHub
#                             and take no lock, local or gs://.
#   -v, --verbose             Log every PR, including the skipped ones.
#       --explain FILE        Debug: run the decision logic over a saved
#                             pullRequest JSON object and print the result.
#       --version             Print the version and exit.
#   -h, --help                This text.
#
# Exit status: 0 nothing failed, 1 something that should have happened did not,
# 2 fatal/usage, 143 or 130 killed by a signal.
#
# A run with nothing to do exits 0: every pull request already up to date is the
# normal steady state, not a warning.
#
# A transient failure on one pull request also exits 0, because the next run
# retries it. Set TRANSIENT_FAILURES_ARE_ERRORS=true if your alerting wants to
# know. Exiting 1 covers a permanent error on a PR, a repository that could not be
# listed at all, and a sweep abandoned after repeated read failures - the cases
# where waiting for the next run is not the whole remedy.
# --- end usage ---
#
# The jq programs below (JQ_LIB, JQ_DECIDE, ...) are single-quoted on
# purpose, so the shell leaves them untouched; only jq's own $vars, passed
# in via --argjson/--arg, are meant to expand.
# shellcheck disable=SC2016
#
# -E matters as much as -e: without errtrace the ERR trap is not inherited into
# function bodies, and almost every command here runs inside one, so an
# unexpected failure would end the run with no terminal event at all.
set -Eeuo pipefail

# The runtime every bot shares lives in ../lib, beside this directory. The image keeps
# the same layout, so one path serves a checkout and the container.
# Built from shell builtins only: the prerequisite check has not run yet, so dirname may
# be one of the programs it reports missing.
BOT_DIR="${BASH_SOURCE[0]%/*}"
[[ "${BOT_DIR}" == "${BASH_SOURCE[0]}" ]] && BOT_DIR=.
BOT_DIR="$(cd "${BOT_DIR}" && pwd)"
LIB_DIR="${LIB_DIR:-${BOT_DIR}/../lib}"

# Checked before anything else is sourced, because the rest of lib/ needs bash 4.4.
# shellcheck source=../lib/preamble.sh
. "${LIB_DIR}/preamble.sh"

VERSION="1.4.0"
TOOL_NAME="copilot-review-bot"

# shellcheck source=../lib/config.sh
. "${LIB_DIR}/config.sh"

# ---------------------------------------------------------------------------
# Configuration (all overridable by environment)
# ---------------------------------------------------------------------------

# The login Copilot's review bot reviews under, lowercased. Compared
# case-insensitively against review authors, requested reviewers and thread openers.
# This is how *detection* works - "has Copilot reviewed this, and is that review
# stale" - and it is deliberately a name test rather than an id test, because
# GitHub's node id for an account is GitHub's to change while the login is the
# stable handle. Requesting a review is the other direction entirely, and uses
# ${REVIEWER}.
#
# One entry, because one is what GitHub reports: GraphQL returns this login on a Bot
# node, with no '[bot]' suffix. 'copilot' and 'github-copilot' used to sit beside it
# as insurance against a rename, but neither is a real account - both 404 on
# api.github.com/users - so they could only ever have matched if GitHub renamed the
# bot to exactly one of those two strings. A rename means editing this list either
# way, so the guesses bought nothing and made the list look like observed fact.
#
# Comma separated, so it needs no shell quoting of brackets in an env var or a
# --set-env-vars value. It is turned into the JSON array jq wants at the one point
# jq is handed it, further down.
COPILOT_LOGINS="${COPILOT_LOGINS:-copilot-pull-request-reviewer}"

# Who to request the review from, as the login the requestReviewsByLogin mutation
# wants. Still a login and not a node id, for the same reason COPILOT_LOGINS is:
# GitHub owns the id and the login is the stable handle.
#
# The default is Copilot's reviewer bot with the '[bot]' suffix GitHub writes bot
# logins with, and that suffix is load bearing - see REVIEWER_FIELD below, which uses
# it to decide which of the mutation's three lists the value belongs in. It is the one
# spelling difference from COPILOT_LOGINS, which holds what GraphQL *reports* on a Bot
# node, and that has no suffix.
#
# Overridable for a person or a team. A value containing '@' cannot travel through
# deploy-job.sh, which joins the job environment with '^@^' - see
# deploy/rate-budget.sh, which refuses an '@' in any jobs.json string. Nothing per job
# sets this, and the '@' forms are refused below anyway, so that costs nothing.
REVIEWER="${REVIEWER:-copilot-pull-request-reviewer[bot]}"

# Which of requestReviewsByLogin's three lists carries ${REVIEWER}. Settled once, from
# the setting, by the case statement in the validation section further down.
REVIEWER_FIELD=""

MENTION_HANDLE="${MENTION_HANDLE:-xrplf-bot}"
MENTION_MAX_AGE_DAYS="${MENTION_MAX_AGE_DAYS:-7}"
MAX_REQUESTS_PER_RUN="${MAX_REQUESTS_PER_RUN:-25}"

# Reactions and error comments the run may write, in total. MAX_REQUESTS_PER_RUN
# bounds review requests and nothing else, and the mention loop writes one mutation
# per unhandled mention with no reference to it. A comment window of 100 plus 100
# threads of 20 is up to 2100 mentions on one pull request, each one a mutation and a
# SLEEP_BETWEEN_MUTATIONS, which is more than any task timeout allows. The remainder
# is left unreacted, which is exactly the state the next run treats as outstanding.
MAX_MENTION_WRITES_PER_RUN="${MAX_MENTION_WRITES_PER_RUN:-50}"

IGNORE_OUTDATED="${IGNORE_OUTDATED:-false}"

# What to do when the branch was force-pushed after a Copilot review and no
# commit on it was authored after that review - a restack or an amend, with
# nothing in the metadata to tell them apart. false waits for a commit that is
# demonstrably new work (anyone can still ask with an @mention); true treats any
# rewrite as new work, which re-reviews on every rebase.
REWRITE_TRIGGERS_REVIEW="${REWRITE_TRIGGERS_REVIEW:-false}"

base_override=""
only_pr=""
explain_file=""
requests_made=0
# Every request the run has tried, successful or not, because the cap is measured
# against attempts: a failing request costs GitHub as much as a successful one.
request_attempts=0
would_request=0
deferrals=0
# PRs skipped this repo because they target another branch. All of them means
# --base matches nothing, which is otherwise a silent successful no-op.
other_base_skips=0
# Reactions and error comments written this run, against MAX_MENTION_WRITES_PER_RUN,
# plus the consecutive-permanent counter that stops a repo-wide reaction failure from
# being retried once per mention. Requests have both guards; without these, mentions
# had neither.
mention_writes=0
consecutive_mention_permanents=0
mention_writes_halted=false
mention_cap_announced=false
requests_halted=false
halt_reason=""
cap_announced=false

# What the state object is called. The bot's only state is the head-commit markers, and
# the name is the one already in the bucket.
STATE_OBJECT="${STATE_OBJECT:-requested.json}"

# shellcheck source=../lib/log.sh
. "${LIB_DIR}/log.sh"
# shellcheck source=../lib/validate.sh
. "${LIB_DIR}/validate.sh"
# shellcheck source=../lib/gh.sh
. "${LIB_DIR}/gh.sh"
# shellcheck source=../lib/state.sh
. "${LIB_DIR}/state.sh"
# shellcheck source=../lib/preflight.sh
. "${LIB_DIR}/preflight.sh"
# shellcheck source=../lib/run.sh
. "${LIB_DIR}/run.sh"

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case "$1" in
        -r | --repo)
            need_value "$1" $#
            repo="$2"
            shift 2
            ;;
        --base)
            need_value "$1" $#
            # A value starting with '-' is almost always the next flag, swallowed
            # because the branch name was left out. Unchecked it is accepted as a
            # branch nothing targets, and every PR is then skipped at DEBUG, so
            # the run reports success having done nothing.
            [[ "$2" == -* ]] && die "--base needs a branch name, not '$2'"
            base_override="$2"
            shift 2
            ;;
        --pr)
            need_value "$1" $#
            only_pr="$2"
            shift 2
            ;;
        --state)
            need_value "$1" $#
            STATE_DIR="$2"
            shift 2
            ;;
        --reviewer)
            need_value "$1" $#
            REVIEWER="$2"
            shift 2
            ;;
        --mention-handle)
            need_value "$1" $#
            MENTION_HANDLE="$2"
            shift 2
            ;;
        --mention-age)
            need_value "$1" $#
            MENTION_MAX_AGE_DAYS="$2"
            shift 2
            ;;
        --max-requests)
            need_value "$1" $#
            MAX_REQUESTS_PER_RUN="$2"
            shift 2
            ;;
        --ignore-outdated)
            IGNORE_OUTDATED=true
            shift
            ;;
        --log-format)
            need_value "$1" $#
            LOG_FORMAT="$2"
            shift 2
            ;;
        -n | --dry-run)
            dry_run=true
            shift
            ;;
        -v | --verbose)
            verbose=true
            shift
            ;;
        --explain)
            need_value "$1" $#
            explain_file="$2"
            shift 2
            ;;
        --version)
            echo "copilot-review-bot.sh ${VERSION}"
            exit 0
            ;;
        -h | --help) usage 0 ;;
        -*) die "unknown option: $1" ;;
        # There are no positional arguments: one spelling per setting, so the
        # repository is named by --repo or ${REPO} and nothing else. '--' therefore has
        # nothing to separate, and lands on the arm above as an unknown option.
        *) die "unexpected argument: $1 (name the repository with --repo owner/name)" ;;
    esac
done

# True when <login> is one of the comma separated COPILOT_LOGINS. The comparison is
# is_copilot's: case insensitive, with blanks around a separator ignored and empty
# entries dropped. Pure shell rather than jq, so the answer is available while options
# are still being validated, which is before require_binaries has run.
names_copilot() { # <login>
    local want="${1,,}" entry
    local -a entries=()
    IFS=',' read -ra entries <<<"${COPILOT_LOGINS}"
    for entry in "${entries[@]}"; do
        entry="${entry#"${entry%%[![:space:]]*}"}"
        entry="${entry%"${entry##*[![:space:]]}"}"
        [[ -n "${entry}" && "${entry,,}" == "${want}" ]] && return 0
    done
    return 1
}

require_integer MAX_REQUESTS_PER_RUN "${MAX_REQUESTS_PER_RUN}"
require_integer MAX_MENTION_WRITES_PER_RUN "${MAX_MENTION_WRITES_PER_RUN}"
require_integer MENTION_MAX_AGE_DAYS "${MENTION_MAX_AGE_DAYS}"
validate_common_config
# Only when set, because empty is how the check is switched off, and it reaches the log as a
# raw JSON number when the warning fires.
require_boolean IGNORE_OUTDATED "${IGNORE_OUTDATED}"
require_boolean REWRITE_TRIGGERS_REVIEW "${REWRITE_TRIGGERS_REVIEW}"
require_handle MENTION_HANDLE "${MENTION_HANDLE}"
# requestReviewsByLogin takes three separate lists - userLogins, botLogins and
# teamSlugs - and the mutation itself does not infer which one a login belongs in: the
# caller has to choose the field. So the choice is settled here, from the shape of the
# value, once per run rather than once per request, and a value that fits none of the
# three is refused before any PR is touched. The rules are gh's own, from
# partitionReviewersByType, because gh made this call until the change described in
# "Asking Copilot, by name" in README.md, so a value that worked then works now.
case "${REVIEWER}" in
    "")
        # Empty would otherwise reach GitHub as an empty list, which requests nobody
        # and still reports success, once per due PR, forever.
        emit ERROR run.fatal "REVIEWER (--reviewer) must not be empty" \
            reason=invalid_reviewer
        exit 2
        ;;
    @*)
        # '@copilot' was gh's alias for the Copilot reviewer and the old default here.
        # The mutation has no notion of it. Refused rather than rewritten, so the
        # setting, the log and the wire all stay the same string.
        #
        # What to write instead depends on which '@' value this is. Only the alias
        # resolves to Copilot; anything else is an ordinary login somebody prefixed out
        # of habit, and telling them to write Copilot's login would be wrong twice.
        if [[ "${REVIEWER,,}" == @copilot ]]; then
            reviewer_fix="write 'copilot-pull-request-reviewer[bot]' for Copilot"
        else
            reviewer_fix="write '${REVIEWER#@}'"
        fi
        emit ERROR run.fatal \
            "REVIEWER (--reviewer) is a login, not gh's '@' alias: ${reviewer_fix}, not '${REVIEWER}'" \
            reason=invalid_reviewer given="${REVIEWER}"
        exit 2
        ;;
    # A '/' can only be a team, and the mutation wants it as owner/slug.
    */*) REVIEWER_FIELD=teamSlugs ;;
    # Quoted, so the brackets are a literal suffix and not a character class. This is
    # how GitHub spells a bot login, and the mutation requires the suffix.
    *'[bot]') REVIEWER_FIELD=botLogins ;;
    *)
        # A Copilot login spelled without the suffix reaches this arm, and userLogins is
        # where GitHub refuses it: once per due PR, until MAX_CONSECUTIVE_PERMANENT
        # halts the run. That is the per-PR failure this whole path exists to avoid, so
        # it is refused here instead, naming the suffix rather than the field.
        if names_copilot "${REVIEWER}"; then
            emit ERROR run.fatal \
                "REVIEWER (--reviewer) is '${REVIEWER}', which COPILOT_LOGINS names as Copilot, but the mutation needs the bot suffix: write '${REVIEWER}[bot]'" \
                reason=invalid_reviewer given="${REVIEWER}" setting=REVIEWER
            exit 2
        fi
        REVIEWER_FIELD=userLogins
        ;;
esac
# --pr reaches the log as a raw JSON number, so a non-numeric value would emit a
# line no JSON parser accepts, losing the severity and labels of the one event
# that reports the failure.
[[ -n "${only_pr}" ]] && require_integer --pr "${only_pr}"

# ---------------------------------------------------------------------------
# jq programs
# ---------------------------------------------------------------------------
# Shared definitions. $copilots is the lowercased login list.
JQ_LIB='
def is_copilot:
    if . == null then false
    else (ascii_downcase) as $l | ($copilots | index($l)) != null
    end;

def is_copilot_actor:
    # Takes an author or requestedReviewer object, not a login. Matching on the
    # login alone would treat a human account that happens to be called
    # "copilot" as the reviewer bot, and a human review would then suppress
    # automatic requests. __typename is already in every payload that has an
    # actor; defaulting it to "Bot" keeps payloads captured before it was
    # selected working under --explain.
    (. != null)
    and ((.login? // null) | is_copilot)
    and (((.__typename? // "Bot") == "Bot"));

def is_marked:
    (.reactionGroups // [])
    | any(.viewerHasReacted == true
          and (.content == "THUMBS_UP" or .content == "THUMBS_DOWN" or .content == "EYES"));

def unquoted:
    # Everything a mention does not count in: block quotes, so quoting a request
    # does not re-fire it, then fenced blocks, indented code blocks and inline
    # code spans, because "you can ask @the-handle to re-review" written as
    # documentation is not a request and must not cost a slot.
    #
    # No apostrophes anywhere in this program. It is a single-quoted shell string,
    # so one would end the string and hand the rest to bash.
    (.body // "")
    | split("\n")
    | map(select(test("^ {0,3}>") | not))
    # From an opening fence to the next one. A fold rather than a regex, because a
    # fence spans lines and test() does not.
    | reduce .[] as $line ({ fenced: false, out: [] };
        if ($line | test("^ {0,3}(```|~~~)")) then .fenced = (.fenced | not)
        elif .fenced then .
        else .out += [$line] end)
    | .out
    # An indented code block is 4 or more spaces. A wrapped list item can reach
    # that too, so this drops the occasional real mention. Not answering is the
    # safe direction, because a mention can always be repeated unindented.
    | map(select(test("^ {4,}") | not))
    | join("\n")
    # Inline spans last, so a span cannot hide a newline from the line rules.
    | gsub("`[^`]*`"; "");

def mentions_bot:
    # Bounded on both sides. Without the left boundary an address such as
    # someone@the-handle.example.com reads as a request.
    unquoted | test("(^|[^A-Za-z0-9_-])@" + $handle + "(?![A-Za-z0-9_-])"; "i");

def thread_opener:
    # Q_PR asks for the opening comment as its own aliased connection, so the
    # thread author is known even when the visible comment window has slid
    # past it. The fallback keeps --explain working on payloads captured
    # before that alias existed.
    ((.opener.nodes[0].author?) // (.comments.nodes[0].author?)) // null;
'

# Reduce one pullRequest object to a single tab-separated decision record.
#
# Fields: id  number  is_draft  base_ref  head_oid  has_review  pending
#         threads  unresolved  reviewed_head  new_work  basis  new_count
#         new_oid  new_date  last_review_at  reviewed_oid  state  commit_total
#         mergeable
#
# New fields are appended, never inserted. The record is read positionally here and
# by index in copilot-review-bot-test.sh, so inserting one silently reassigns every
# field after it.
#
# "new_work" is the interesting one. Preferred method is positional: find the
# commit Copilot last reviewed in the PR's commit list and ask whether anything
# after it is a non-merge commit (parents == 1).
#
# The commit is absent from that list for two different reasons, and they need
# different answers. If the PR has more commits than the window, the reviewed one is
# provably at least a window behind the head, so there is new work by definition.
# Otherwise the branch was rewritten - force push, rebase, squash - and the answer is
# inferred from authored dates.
JQ_DECIDE="${JQ_LIB}"'
. as $pr
| (($pr.reviews.nodes // []) | map(select(.author | is_copilot_actor))) as $creviews
| ($creviews | sort_by(.submittedAt // "") | last) as $lastr
| ($lastr.submittedAt // "") as $rtime
| ($lastr.commit.oid // "") as $roid
| (($pr.reviewRequests.nodes // []) | any(.requestedReviewer | is_copilot_actor)) as $pending
| (($pr.commits.nodes // [])
   | map({ oid: .commit.oid,
           merge: ((.commit.parents.totalCount // 1) > 1),
           authored: (.commit.authoredDate // "") })) as $commits
# Absent on a payload captured before totalCount was selected, which is what the
# fallback to the window length is for: it makes $window_exceeded false, so such a
# payload explains exactly as it did before.
| (($pr.commits.totalCount // ($commits | length))) as $commit_total
| (($pr.reviewThreads.nodes // [])
   | map(select(thread_opener | is_copilot_actor))) as $cthreads
| ($cthreads
   | map(select(.isResolved != true
                and (if $ignore_outdated then .isOutdated != true else true end)))
   | length) as $unresolved
| (($lastr != null) and ($roid == $pr.headRefOid)) as $reviewed_head

# Where the reviewed commit sits in the current commit list. Present means the
# branch was appended to and the question is exact.
| ($commits | map(.oid) | index($roid)) as $idx

# Absent for one of two reasons. The PR has more commits than the window, so the
# reviewed one fell off the end; or the branch was rewritten. Only the second is
# ambiguous, so they must not share a basis.
| (($commit_total > ($commits | length))) as $window_exceeded

# Candidate new work. With the anchor present, everything after it. Without it,
# commits *authored* after the review - committer dates are useless here,
# because a rebase stamps every commit with the time of the rebase, which made
# the commit Copilot had already reviewed look brand new.
| (if $lastr == null then []
   elif $idx != null then ($commits[($idx + 1):] | map(select(.merge | not)))
   else ($commits | map(select((.merge | not) and (.authored > $rtime))))
   end) as $new

| (if $lastr == null then "no-review"
   elif $idx != null then "position"
   elif $window_exceeded then "window"
   elif ($new | length) > 0 then "authored"
   elif (($commits | any(.merge | not)) and ($roid != $pr.headRefOid)) then "rewritten"
   else "none"
   end) as $basis

# "rewritten" is the genuinely ambiguous case: the branch was rewritten but
# nothing on it was authored after the review, so this is a rebase or an amend
# and there is no way to tell which from the metadata alone.
#
# "window" is not ambiguous at all. The reviewed commit is behind a full window of
# commits, so whatever else happened there is new work, and the authored-date
# comparison must not get a say: it answers "no" whenever the window happens to hold
# only commits written before the review, which is exactly what a long-lived PR that
# repeatedly merges its base branch produces.
| (if $lastr == null then false
   elif $basis == "window" then true
   elif $basis == "rewritten" then $rewrite_triggers
   else (($new | length) > 0)
   end) as $new_work

| [ $pr.id,
    ($pr.number | tostring),
    (if $pr.isDraft then "1" else "0" end),
    ($pr.baseRefName // ""),
    ($pr.headRefOid // ""),
    (if $lastr == null then "0" else "1" end),
    (if $pending then "1" else "0" end),
    ($cthreads | length | tostring),
    ($unresolved | tostring),
    (if $reviewed_head then "1" else "0" end),
    (if $new_work then "1" else "0" end),
    $basis,
    ($new | length | tostring),
    (($new | last | .oid) // "-"),
    (($new | last | .authored) // "-"),
    (if $rtime == "" then "-" else $rtime end),
    (if $roid == "" then "-" else $roid end),
    # OPEN when the field is absent, so a payload captured before it was selected
    # still explains under --explain.
    ($pr.state // "OPEN"),
    ($commit_total | tostring),
    # UNKNOWN when absent, for the same reason, and it reads correctly either way:
    # a payload captured before this field existed genuinely does not know.
    ($pr.mergeable // "UNKNOWN") ]
| @tsv
'

# Emit one line per unhandled @handle mention: id, kind, createdAt, author.
# Quoted lines (starting with ">") do not count, so quoting somebody else's
# request does not re-trigger it. Comments already carrying one of this
# account's marker reactions, comments by this account, and comments older
# than $since are dropped.
JQ_MENTIONS="${JQ_LIB}"'
[ ((.comments.nodes // []) | map(. + { kind: "comment" })),
  ([ (.reviewThreads.nodes // [])[] | (.comments.nodes // [])[] ] | map(. + { kind: "review-comment" })) ]
| add // []
| map(select((.createdAt // "") >= $since))
| map(select(((.author.login) // "") != $viewer))
| map(select(mentions_bot))
| map(select(is_marked | not))
| .[]
| [ .id, .kind, (.createdAt // ""), ((.author.login) // "?") ]
| @tsv
'

jq_args=(
    --argjson ignore_outdated "${IGNORE_OUTDATED}"
    --argjson rewrite_triggers "${REWRITE_TRIGGERS_REVIEW}"
    --arg handle "${MENTION_HANDLE}"
)

# The fourth argument, $copilots, completes jq_args. It is the only one that needs jq
# to build, so it is appended from the preflight - after require_binaries - rather
# than here, where a missing jq would produce a raw shell error instead of the event
# that names it.
#
# This is also the one place the comma separated COPILOT_LOGINS becomes the JSON array
# the jq programs expect, so is_copilot and is_copilot_actor need no notion of the
# configuration format. -s reads the whole value rather than a line at a time, so a
# value that somehow carries a newline still yields exactly one array instead of two
# documents and an unparseable --argjson. Blanks around a separator are trimmed and
# empty entries dropped, so "a, b," is the same list as "a,b".
parse_copilot_logins() {
    local list
    list="$(jq -Rsc 'split(",") | map(gsub("^\\s+|\\s+$";"")) | map(select(length > 0))' \
        <<<"${COPILOT_LOGINS}")" || list=""
    # jq -c prints an empty array as exactly this, so no second jq call is needed to
    # tell "no logins at all" from a list.
    if [[ -z "${list}" || "${list}" == "[]" ]]; then
        emit ERROR run.fatal \
            "COPILOT_LOGINS must name at least one login, comma separated, for example 'copilot,github-copilot', not '${COPILOT_LOGINS}'" \
            reason=bad_option setting=COPILOT_LOGINS given="${COPILOT_LOGINS}"
        exit 2
    fi
    jq_args+=(--argjson copilots "${list}")
}

# ---------------------------------------------------------------------------
# GraphQL documents
# ---------------------------------------------------------------------------
Q_REPO_PRS='
query($owner: String!, $name: String!, $cursor: String) {
  repository(owner: $owner, name: $name) {
    defaultBranchRef { name }
    pullRequests(states: OPEN, first: 100, after: $cursor,
                 orderBy: {field: UPDATED_AT, direction: ASC}) {
      pageInfo { hasNextPage endCursor }
      nodes { number }
    }
  }
}'

# Everything needed to decide about one PR, in a single round trip.
#
# Every connection here takes the *newest* slice, because every question asked
# of it is about recent state. `last` matters on a heavily discussed PR: the
# oldest hundred threads would hide Copilot's, so an unresolved thread reads as
# resolved and the PR gets a re-review it has not earned. Review threads carry two
# questions at once - who opened it, and does anybody mention the bot in it - which
# want opposite ends of the comment list, so the opener is fetched under its own
# alias.
Q_PR='
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id
      number
      isDraft
      # The sweep lists OPEN only, but --pr bypasses the list, so without this a
      # merged or closed PR could have a review requested on it.
      state
      baseRefName
      headRefOid
      # CONFLICTING, MERGEABLE, or UNKNOWN. GitHub computes this in the background and
      # asking is what starts the computation, so UNKNOWN means "no answer yet" rather
      # than anything about the PR. A request needs MERGEABLE: the other two both stop
      # it. See "Conflicts with the base branch" in README.md.
      mergeable
      reviewRequests(first: 100) {
        nodes {
          requestedReviewer {
            __typename
            ... on Bot { login }
            ... on User { login }
          }
        }
      }
      reviews(last: 100) {
        nodes {
          submittedAt
          # __typename so a human account named "copilot" is not mistaken for
          # the reviewer bot. A dismissed review still counts as a review here:
          # see "Known limitations" in README.md.
          author { __typename login }
          commit { oid }
        }
      }
      reviewThreads(last: 100) {
        nodes {
          isResolved
          isOutdated
          # Whoever opened the thread owns it, and that is the only thing this
          # connection is for.
          opener: comments(first: 1) { nodes { author { __typename login } } }
          comments(last: 20) {
            nodes {
              id
              createdAt
              body
              author { login }
              reactionGroups { content viewerHasReacted }
            }
          }
        }
      }
      comments(last: 100) {
        nodes {
          id
          createdAt
          body
          author { login }
          reactionGroups { content viewerHasReacted }
        }
      }
      commits(last: 100) {
        # Whether the window slid. Without it, a reviewed commit that is simply
        # older than the newest hundred is indistinguishable from a force push,
        # and the PR is then skipped as a restack on every run forever.
        totalCount
        nodes {
          commit {
            oid
            # authoredDate is when the work was written, and a rebase leaves it
            # alone. That is what makes "is this new work?" answerable after a
            # force push, where a committer date would say everything is new.
            authoredDate
            parents { totalCount }
          }
        }
      }
    }
  }
}'

M_ADD_REACTION='
mutation($subjectId: ID!, $content: ReactionContent!) {
  addReaction(input: {subjectId: $subjectId, content: $content}) {
    reaction { content }
  }
}'

M_ADD_COMMENT='
mutation($subjectId: ID!, $body: String!) {
  addComment(input: {subjectId: $subjectId, body: $body}) {
    clientMutationId
  }
}'

# The review request. By login, not by node id: GitHub owns Copilot's id, and the
# id-based `requestReviews` accepts any well-formed one, so a stale id succeeds, files
# the request against an account that reviews nothing, and leaves the PR looking
# reviewed-pending forever. A login that stops resolving is an error instead.
#
# REVIEWER_FIELD is substituted in, because the three kinds of reviewer are three
# separate input fields rather than one polymorphic list. It is one of three keywords
# settled at startup from the setting, never anything read from GitHub, and the login
# itself travels as a GraphQL variable, so nothing GitHub-supplied reaches the
# document.
#
# union: true adds to the reviewer set. The alternative replaces it, which is what gh
# did, and that needs the current reviewers read first and drops a human reviewer on
# any race between the read and the write.
M_REQUEST_REVIEW='
mutation($pullRequestId: ID!, $login: String!) {
  requestReviewsByLogin(input: {pullRequestId: $pullRequestId,
                                REVIEWER_FIELD: [$login],
                                union: true}) {
    clientMutationId
  }
}'

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
# Nothing further can be filed once the budget is gone, either because the cap
# is reached or because repeated transient failures halted requests. Under
# --dry-run the counter never moves, so a dry run always walks every PR and
# reports the full inventory.
requests_exhausted() {
    [[ "${requests_halted}" == true ]] && return 0
    ((request_attempts >= MAX_REQUESTS_PER_RUN))
}

# Why the run stopped asking: prose for the message, a code for filtering.
#
# halt_reason covers only the request breakers. stop_reason is the wider question
# "why did the sweep stop", which the read breaker and the run deadline also
# answer, and they must not be reported as the request cap: a repo skipped because
# GitHub was unreadable must not be reported as the request cap.
stop_reason=""

budget_reason_code() {
    if [[ "${requests_halted}" == true ]]; then
        printf '%s' "${halt_reason:-requests_halted}"
    else
        printf '%s' "${stop_reason:-run_limit}"
    fi
}

# Why the *sweep* stopped, which is what run.done reports. stop_reason wins over
# halt_reason here, the opposite way round from budget_reason_code: a run that halted
# requests on transient failures and then abandoned the sweep on read failures has to
# report the read failures, or a dashboard counting them from run.done undercounts.
stop_reason_code() {
    if [[ -n "${stop_reason}" ]]; then
        printf '%s' "${stop_reason}"
    elif [[ "${requests_halted}" == true ]]; then
        printf '%s' "${halt_reason:-requests_halted}"
    else
        printf '%s' run_limit
    fi
}

budget_reason() {
    if [[ "${requests_halted}" != true ]]; then
        case "${stop_reason}" in
            read_failures)
                printf 'the sweep was abandoned after repeated read failures, so GitHub looked unhealthy'
                return
                ;;
            run_deadline)
                printf 'the run deadline of %ss was reached' "${RUN_DEADLINE_SECONDS}"
                return
                ;;
        esac
    fi
    case "${halt_reason}" in
        transient_failures)
            printf 'requests were halted after repeated transient failures'
            ;;
        permanent_failures)
            printf 'requests were halted after repeated permanent failures, which usually means a repo-wide permission or licensing problem rather than anything about these PRs'
            ;;
        *)
            printf 'the run limit of %s review requests is reached' "${MAX_REQUESTS_PER_RUN}"
            ;;
    esac
}

# Files the review request.
#   0 - requested (or would have been, under --dry-run)
#   1 - failed permanently; REQUEST_ERROR holds a one-line summary
#   2 - deferred because the per-run cap is reached, or because requests have
#       been halted for this run. Not a failure: the next run picks it up.
#   3 - failed transiently (5xx, rate limit, network). Also picked up by the
#       next run, so it must not consume a mention either: a thumbs-down would
#       mark that comment answered forever over a blip.
#
# The class is settled here, before the PR is touched, because the reaction
# that gets applied is a permanent record of a decision that may not be.
REQUEST_ERROR=""
REQUEST_CLASS=""
# The PR is named by its node id and nothing else, because that is all the mutation
# takes: the repository is implicit in the id, and the number is already on every
# event through ctx_pr.
request_review() { # <pr-id>
    local pr_id="$1"
    REQUEST_ERROR=""
    REQUEST_CLASS=""

    if requests_exhausted; then
        deferrals=$((deferrals + 1))
        # The scan stops as soon as the budget runs out, so this is announced
        # once per run at most. The remaining PRs are never even fetched.
        if [[ "${cap_announced}" != true ]]; then
            cap_announced=true
            emit WARNING review.deferred \
                "$(budget_reason); deferring to the next run" \
                reason="$(budget_reason_code)" limit#="${MAX_REQUESTS_PER_RUN}"
        else
            emit DEBUG review.deferred "deferred to the next run" \
                reason="$(budget_reason_code)" limit#="${MAX_REQUESTS_PER_RUN}"
        fi
        return 2
    fi

    if [[ "${dry_run}" == true ]]; then
        would_request=$((would_request + 1))
        return 0
    fi

    # Counted before the call, so a failure consumes the budget too.
    request_attempts=$((request_attempts + 1))

    # One mutation, carrying a login and no node id for the reviewer, additive rather
    # than replacing. See M_REQUEST_REVIEW for each of those three choices, and
    # "Asking Copilot, by name" in README.md for why this is not `gh pr edit`.
    if gql_mutate "${M_REQUEST_REVIEW/REVIEWER_FIELD/${REVIEWER_FIELD}}" \
        -f pullRequestId="${pr_id}" -f login="${REVIEWER}"; then
        requests_made=$((requests_made + 1))
        consecutive_transients=0
        consecutive_permanents=0
        return 0
    fi

    REQUEST_ERROR="$(error_summary "$(last_error)")"
    REQUEST_CLASS="$(classify_failure "$(last_error)")"

    if [[ "${REQUEST_CLASS}" == transient ]]; then
        transients=$((transients + 1))
        consecutive_permanents=0
        consecutive_transients=$((consecutive_transients + 1))
        if ((consecutive_transients >= MAX_CONSECUTIVE_TRANSIENT)); then
            requests_halted=true
            halt_reason=transient_failures
            emit WARNING requests.halted \
                "halting review requests for this run after consecutive transient failures; the remaining PRs are deferred to the next run" \
                consecutive_transient_failures#="${consecutive_transients}" \
                threshold#="${MAX_CONSECUTIVE_TRANSIENT}"
        fi
        return 3
    fi

    # A permanent failure is nearly always a repo-wide fact, so stop rather than
    # repeating the same rejected write once per open PR.
    consecutive_transients=0
    consecutive_permanents=$((consecutive_permanents + 1))
    if ((consecutive_permanents >= MAX_CONSECUTIVE_PERMANENT)); then
        requests_halted=true
        halt_reason=permanent_failures
        emit ERROR requests.halted \
            "halting review requests for this run after consecutive permanent failures; this is usually the account losing the Triage role, Copilot having no seat on the repo, or ${REVIEWER} no longer resolving, rather than anything about these PRs" \
            consecutive_permanent_failures#="${consecutive_permanents}" \
            threshold#="${MAX_CONSECUTIVE_PERMANENT}" \
            reviewer="${REVIEWER}" reviewer_field="${REVIEWER_FIELD}" \
            error="${REQUEST_ERROR}" remedy=check_role_seat_and_reviewer
    fi
    return 1
}

# 0 added (or nothing to do), 1 failed permanently, 3 failed transiently. The
# split matters because the caller sets exit_status from it, and a 502 on a
# reaction is not something a human needs to look at.
react() { # <subject-id> <THUMBS_UP|THUMBS_DOWN|EYES>
    if [[ "${dry_run}" == true ]]; then
        emit INFO reaction.added "reaction not added, this is a dry run" \
            reaction="$2" dry_run#=true
        return 0
    fi
    if ! gql_mutate "${M_ADD_REACTION}" -f subjectId="$1" -f content="$2"; then
        # A duplicate reaction is not worth escalating. Matched on the whole phrase
        # rather than on "already" alone: that word also appears in errors that are
        # real failures ("has already been archived"), and treating one of those as
        # success marks the mention answered forever.
        if grep -qiE 'already (exists|been (taken|added))' <<<"$(last_error)"; then
            emit DEBUG reaction.exists "reaction already present" reaction="$2"
            return 0
        fi
        local class
        class="$(classify_failure "$(last_error)")"
        # Severity follows the class, as review.request_failed does. The permanent case
        # sets exit_status, so the one line describing what to look at must not be a
        # WARNING while the run reports failure.
        emit "$(if [[ "${class}" == transient ]]; then printf WARNING; else printf ERROR; fi)" \
            reaction.failed "could not add the reaction" \
            reaction="$2" failure_class="${class}" \
            retryable#="$(if [[ "${class}" == transient ]]; then printf true; else printf false; fi)" \
            error="$(error_summary "$(last_error)")"
        [[ "${class}" == transient ]] && return 3
        return 1
    fi
    # INFO, not DEBUG: a reaction is visible to everyone on the PR. comment_id is
    # here so mention.answering can stay at DEBUG and this line still says which
    # comment was marked.
    emit INFO reaction.added "reaction added" \
        reaction="$2" comment_id="$1" dry_run#=false
    return 0
}

post_comment() { # <pr-id> <body>
    if [[ "${dry_run}" == true ]]; then
        emit INFO comment.posted "comment not posted, this is a dry run" \
            body="$2" dry_run#=true
        return 0
    fi
    if ! gql_mutate "${M_ADD_COMMENT}" -f subjectId="$1" -f body="$2"; then
        emit WARNING comment.failed "could not post the comment" \
            error="$(error_summary "$(last_error)")"
        return 1
    fi
    # A comment is visible to everyone on the PR, so it is worth an event even
    # when it worked.
    emit INFO comment.posted "comment posted" body="$2" dry_run#=false
    return 0
}

# ---------------------------------------------------------------------------
# Per-PR handling
# ---------------------------------------------------------------------------
# The decision record uses 1/0 flags; logs read better as real booleans.
bool_json() { if [[ "$1" == 1 ]]; then printf 'true'; else printf 'false'; fi; }

# handle_pr sets the PR log context and has many early returns, so the context
# is cleared here rather than at each of them.
decide_pr() { # <owner> <name> <base-branch> <pr-json-file>
    handle_pr "$@"
    ctx_pr=""
    # The payload is finished with, and on Cloud Run the filesystem is memory:
    # keeping every PR's until the exit trap grows linearly with the repo.
    rm -f "$4"
}

# Why a request is due: prose for the message, a code for filtering. Spelling out
# which commit drove the decision, and how it was established, is what makes a
# wrong call auditable from the log alone. Sets WHY and WHY_CODE.
WHY=""
WHY_CODE=""
describe_basis() { # <basis> <threads> <new-count> <reviewed-oid> <new-oid> <new-date> <last-review-at> <commit-total>
    local basis="$1" threads="$2" new_count="$3" reviewed_oid="$4" new_oid="$5" \
        new_date="$6" last_review_at="$7" commit_total="$8"
    case "${basis}" in
        position)
            WHY="${threads} Copilot thread(s), all resolved; ${new_count}"
            WHY+=" non-merge commit(s) added after the reviewed commit"
            WHY+=" ${reviewed_oid:0:8}, newest ${new_oid:0:8}"
            WHY_CODE=new_commits_after_reviewed
            ;;
        window)
            WHY="${threads} Copilot thread(s), all resolved; the reviewed commit"
            WHY+=" ${reviewed_oid:0:8} is not among the 100 most recent of this"
            WHY+=" PR's ${commit_total} commits, so it is at least 100 commits"
            WHY+=" behind the head"
            WHY_CODE=reviewed_commit_behind_window
            ;;
        # "rewritten" rather than "the branch was rewritten": the reviewed commit
        # being absent from the window is the observation, and a rewrite is only the
        # likeliest explanation for it.
        authored)
            WHY="${threads} Copilot thread(s), all resolved; the reviewed commit"
            WHY+=" ${reviewed_oid:0:8} is not among the commits examined, and"
            WHY+=" ${new_count} non-merge commit(s) were authored after"
            WHY+=" ${last_review_at} (newest ${new_oid:0:8}, authored ${new_date})"
            WHY_CODE=new_commits_authored_after_review
            ;;
        rewritten)
            WHY="${threads} Copilot thread(s), all resolved; the reviewed commit"
            WHY+=" ${reviewed_oid:0:8} is not among the commits examined and"
            WHY+=" nothing was authored after it - a restack or an amend,"
            WHY+=" counted as new work because REWRITE_TRIGGERS_REVIEW=true"
            WHY_CODE=rewritten_counted_as_new_work
            ;;
        # Unreachable: new_work is only true for the three above. A guard rather
        # than a message, so an unhandled basis cannot pass for a real reason.
        *)
            WHY="internal error: unhandled basis '${basis}'"
            WHY_CODE=internal_unhandled_basis
            ;;
    esac
}

# Emit the single event that describes how a review request turned out, and do
# the bookkeeping that follows from it. One event name per outcome, with
# `trigger` distinguishing a mention from the scheduled sweep, so a filter on
# `event` covers both paths.
#
# Returns <rc> unchanged, because the caller still owns the part that genuinely
# differs between the two paths: what reaction, if any, to leave on a comment.
report_request_outcome() { # <rc> <trigger> <marker-key> <head-oid> [attrs...]
    local rc="$1" trigger="$2" marker="$3" head="$4"
    shift 4
    case "${rc}" in
        0)
            # The message follows the flag, as reaction.added and comment.posted
            # already do. A dry run that says "requested" contradicts its own
            # run.done, which says "would be filed".
            emit INFO review.requested \
                "$(if [[ "${dry_run}" == true ]]; then
                    printf 'Copilot review not requested, this is a dry run'
                else printf 'Copilot review requested'; fi)" \
                trigger="${trigger}" "$@" dry_run#="${dry_run}"
            marker_write "${marker}" "${head}"
            ;;
        2)
            # request_review has already emitted review.deferred with the reason
            # the budget ran out. A second one here would double every count and
            # give `reason` two meanings under one event name.
            ;;
        3)
            emit WARNING review.request_failed \
                "transient failure requesting a Copilot review, will retry on the next run" \
                trigger="${trigger}" "$@" failure_class=transient retryable#=true \
                error="${REQUEST_ERROR}"
            if [[ "${TRANSIENT_FAILURES_ARE_ERRORS}" == true ]]; then
                exit_status=1
            fi
            ;;
        *)
            emit ERROR review.request_failed "failed to request a Copilot review" \
                trigger="${trigger}" "$@" failure_class=permanent retryable#=false \
                error="${REQUEST_ERROR}"
            exit_status=1
            ;;
    esac
    return "${rc}"
}

# Whether another reaction or error comment may be written this run. Bounded for the
# two reasons requests are: a per-run cap, so one heavily discussed PR cannot spend the
# whole task timeout one mutation and one sleep at a time, and a consecutive-permanent
# breaker, so a token that has lost write access is reported once rather than once per
# mention. An unreacted comment is already the state the next run treats as
# outstanding, so stopping early loses nothing.
mention_writes_exhausted() {
    [[ "${mention_writes_halted}" == true ]] && return 0
    ((mention_writes >= MAX_MENTION_WRITES_PER_RUN))
}

# Answer every unhandled @handle mention on one PR.
#
# 0  nothing to answer, or answered with EYES: carry on to the automatic checks,
#    which reach the same conclusion and skip.
# 1  this PR is settled for this run, and the caller must not fall through. Either a
#    request was attempted for it - falling through would file it twice and burn
#    another slot - or the mention scan itself failed, or the request was deferred,
#    failed transiently, or is held on a conflict, and the next run should see the
#    mention as outstanding.
handle_mentions() { # <pr-id> <marker> <head-oid> <reviewed-head> <pending> <mergeable> <file>
    local pr_id="$1" marker="$2" head_oid="$3" \
        reviewed_head="$4" pending="$5" mergeable="$6" file="$7"
    local mentions="" attempted=false result=""
    local jq_err="${TMPDIR_RUN}/jq-error"
    # Guarded like the decision above: an unguarded assignment propagates a jq
    # failure straight out of the script, with no event logged.
    if ! mentions="$(jq -r "${jq_args[@]}" --arg viewer "${viewer}" \
        --arg since "${MENTION_SINCE}" "${JQ_MENTIONS}" "${file}" 2>"${jq_err}")"; then
        emit ERROR pr.mentions_failed "could not scan the PR for mentions" \
            file="${file}" error="$(error_summary "$(head -3 "${jq_err}" 2>/dev/null || true)")"
        exit_status=1
        return 1
    fi
    [[ -n "${mentions}" ]] || return 0

    # Decide once for the PR, then answer every unhandled mention on it.
    local want_request=true reason="" reason_code=""
    if [[ "${reviewed_head}" == 1 ]]; then
        want_request=false
        reason="Copilot has already reviewed the head commit"
        reason_code=already_reviewed_head
    elif [[ "${pending}" == 1 ]]; then
        want_request=false
        reason="a Copilot review is already pending on this PR"
        reason_code=request_pending
    elif [[ "${mergeable}" != MERGEABLE ]]; then
        # A mention bypasses the draft and base-branch gates, because somebody asking
        # by name has overridden the policy those two encode. It does not bypass this
        # one: a review of a diff that cannot merge, or that GitHub cannot confirm
        # merges, is of no use to whoever asked. Same rule as the automatic path.
        #
        # Tested after the two above, not before, so a conflicting PR that Copilot has
        # already reviewed still answers EYES. The asker has their review, and holding
        # their comment for a conflict they may never fix would leave it unanswered
        # forever.
        #
        # This is the one outcome that writes no reaction, which is how every unsettled
        # outcome is handled here. Once the branch merges cleanly, the next run sees the
        # mention still outstanding and honors it with no second ask. A reaction is
        # permanent bookkeeping, so it would close a request that was never served. If
        # it never merges cleanly, the mention ages out of the --mention-age window on
        # its own.
        if [[ "${mergeable}" == CONFLICTING ]]; then
            emit DEBUG mention.deferred \
                "mention left outstanding: the branch conflicts with the base branch" \
                trigger=mention reason=conflicting mergeable="${mergeable}"
        else
            emit DEBUG mention.deferred \
                "mention left outstanding: GitHub has not established whether the branch merges cleanly" \
                trigger=mention reason=mergeable_unknown mergeable="${mergeable}"
        fi
        return 1
    fi

    if [[ "${want_request}" == true ]]; then
        local rc=0
        request_review "${pr_id}" || rc=$?
        report_request_outcome "${rc}" mention "${marker}" "${head_oid}" \
            handle="${MENTION_HANDLE}" head="${head_oid}" || true
        case "${rc}" in
            0)
                attempted=true
                result=THUMBS_UP
                ;;
            2 | 3)
                # Neither outcome is settled, so the comment is left unreacted and
                # the next run still sees it as outstanding: a reaction is permanent
                # and a 502 or a deferral is not.
                return 1
                ;;
            *)
                attempted=true
                result=THUMBS_DOWN
                ;;
        esac
    else
        emit DEBUG mention.no_action "mention needs no action: ${reason}" \
            trigger=mention reason="${reason_code}" reaction=EYES
        result=EYES
    fi

    local cid="" kind="" created="" author="" react_rc=0
    while IFS=$'\t' read -r cid kind created author; do
        [[ -z "${cid}" ]] && continue
        if mention_writes_exhausted; then
            if [[ "${mention_cap_announced}" != true ]]; then
                mention_cap_announced=true
                emit WARNING mention.writes_halted \
                    "no more reactions will be written this run; the remaining mentions stay unanswered and the next run picks them up" \
                    reason="$(if [[ "${mention_writes_halted}" == true ]]; then
                        printf permanent_failures
                    else printf write_cap; fi)" \
                    written#="${mention_writes}" limit#="${MAX_MENTION_WRITES_PER_RUN}"
            fi
            break
        fi
        emit DEBUG mention.answering "answering a mention" \
            reaction="${result}" comment_id="${cid}" comment_kind="${kind}" \
            comment_author="${author}" comment_created_at="${created}"
        react_rc=0
        mention_writes=$((mention_writes + 1))
        react "${cid}" "${result}" || react_rc=$?
        # A transient reaction failure leaves the comment unreacted, which is
        # exactly the state the next run treats as still outstanding, so it
        # only fails the run if the operator asked for that.
        if ((react_rc == 3)); then
            consecutive_mention_permanents=0
            [[ "${TRANSIENT_FAILURES_ARE_ERRORS}" == true ]] && exit_status=1
        elif ((react_rc != 0)); then
            exit_status=1
            consecutive_mention_permanents=$((consecutive_mention_permanents + 1))
            # Nearly always repo-wide - the token lost Issues: write, say - so there is
            # nothing to learn from failing the same way once per remaining mention.
            if ((consecutive_mention_permanents >= MAX_CONSECUTIVE_PERMANENT)); then
                mention_writes_halted=true
            fi
        else
            consecutive_mention_permanents=0
        fi
    done <<<"${mentions}"

    if [[ "${result}" == THUMBS_DOWN ]] && ! mention_writes_exhausted; then
        mention_writes=$((mention_writes + 1))
        post_comment "${pr_id}" \
            "@${MENTION_HANDLE} could not request a Copilot review: \`${REQUEST_ERROR}\`" ||
            true
    fi

    # Settled for this run: falling through would file the same request twice. Only
    # an EYES outcome, meaning nothing to do, continues to the automatic checks.
    [[ "${attempted}" == true ]] && return 1
    return 0
}

handle_pr() { # <owner> <name> <base-branch> <pr-json-file>
    local owner="$1" name="$2" base="$3" file="$4"
    local decision="" marker=""

    ctx_repo="${owner}/${name}"
    ctx_pr=""
    # jq's own error goes to a file, not to stderr: stderr is the same stream the
    # events go to, and a raw multi-line jq message there breaks the
    # one-JSON-object-per-line contract every consumer of this log relies on.
    local jq_err="${TMPDIR_RUN}/jq-error"
    if ! decision="$(jq -r "${jq_args[@]}" "${JQ_DECIDE}" "${file}" 2>"${jq_err}")"; then
        emit ERROR pr.evaluate_failed "could not evaluate the PR payload" \
            file="${file}" error="$(error_summary "$(head -3 "${jq_err}" 2>/dev/null || true)")"
        exit_status=1
        return
    fi

    local pr_id="" number="" is_draft="" base_ref="" head_oid="" has_review="" \
        pending="" threads="" unresolved="" reviewed_head="" new_work="" \
        basis="" new_count="" new_oid="" new_date="" last_review_at="" \
        reviewed_oid="" pr_state="" commit_total="" mergeable=""
    IFS=$'\t' read -r pr_id number is_draft base_ref head_oid has_review pending \
        threads unresolved reviewed_head new_work basis new_count new_oid \
        new_date last_review_at reviewed_oid pr_state commit_total \
        mergeable <<<"${decision}"

    ctx_pr="${number}"

    # Only reachable through --pr, which bypasses the OPEN-only list.
    if [[ "${pr_state}" != OPEN ]]; then
        emit INFO pr.skipped "skipped: the pull request is not open" \
            reason=not_open state="${pr_state}"
        return
    fi

    # The full decision record, as attributes: enough to reconstruct any
    # verdict from the log alone without re-querying GitHub.
    emit DEBUG pr.evaluated "evaluated" \
        draft#="$(bool_json "${is_draft}")" \
        base="${base_ref}" head="${head_oid}" \
        has_copilot_review#="$(bool_json "${has_review}")" \
        request_pending#="$(bool_json "${pending}")" \
        copilot_threads#="${threads}" unresolved_threads#="${unresolved}" \
        reviewed_head#="$(bool_json "${reviewed_head}")" \
        reviewed_commit="${reviewed_oid}" last_review_at="${last_review_at}" \
        new_work#="$(bool_json "${new_work}")" basis="${basis}" \
        new_non_merge_count#="${new_count}" commit_total#="${commit_total}" \
        newest_commit="${new_oid}" newest_authored_at="${new_date}" \
        mergeable="${mergeable}"

    marker="$(marker_key "${owner}" "${name}" "${number}")"

    # --- A. mention handling, on every open PR ------------------------------
    # Returns 1 when it filed a request, which settles the PR for this run.
    local mention_rc=0
    handle_mentions "${pr_id}" "${marker}" \
        "${head_oid}" "${reviewed_head}" "${pending}" "${mergeable}" \
        "${file}" || mention_rc=$?
    ((mention_rc == 1)) && return

    # --- B. automatic requests, gated on draft + base branch ----------------
    if [[ "${is_draft}" == 1 ]]; then
        emit DEBUG pr.skipped "skipped: draft" reason=draft
        return
    fi
    # --pr names one PR deliberately, so the base gate does not apply to it: gating
    # would make the flag a silent no-op for any PR off the default branch, which is
    # the opposite of what somebody reaching for it wants.
    if [[ -z "${only_pr}" && "${base_ref}" != "${base}" ]]; then
        other_base_skips=$((other_base_skips + 1))
        emit DEBUG pr.skipped "skipped: does not target the base branch" \
            reason=other_base base="${base_ref}" expected_base="${base}"
        return
    fi
    if [[ -n "${only_pr}" && "${base_ref}" != "${base}" ]]; then
        emit INFO pr.base_gate_bypassed \
            "this PR targets ${base_ref} rather than ${base}, but --pr named it explicitly" \
            base="${base_ref}" expected_base="${base}"
    fi
    if [[ "${pending}" == 1 ]]; then
        emit DEBUG pr.skipped "skipped: a Copilot review request is already pending" \
            reason=request_pending
        return
    fi
    if [[ "${reviewed_head}" == 1 ]]; then
        emit DEBUG pr.skipped "skipped: Copilot already reviewed the head commit" \
            reason=already_reviewed_head head="${head_oid}"
        return
    fi
    if marker_matches "${marker}" "${head_oid}"; then
        emit DEBUG pr.skipped "skipped: already requested for this head commit" \
            reason=already_requested head="${head_oid}"
        return
    fi
    # After the three checks above rather than before them, so this reason means "a
    # request was prevented here" rather than "and it also does not merge". The three of
    # them all say a review already exists or was just asked for, which is the more
    # useful answer when both are true.
    #
    # Tested for MERGEABLE rather than against CONFLICTING, so a request needs GitHub to
    # have positively established that the branch merges. UNKNOWN is not a conflict and
    # is not the author's to fix - see "Conflicts with the base branch" in README.md -
    # but it is treated as one here deliberately. Writing the rule this way also fails
    # closed on any MergeableState value GitHub adds later.
    if [[ "${mergeable}" != MERGEABLE ]]; then
        # Two reasons, not one, because the log must not report a conflict on a PR that
        # has none. A run full of mergeable_unknown is a GitHub problem; a run full of
        # conflicting is a repository problem.
        if [[ "${mergeable}" == CONFLICTING ]]; then
            emit DEBUG pr.skipped "skipped: the branch conflicts with the base branch" \
                reason=conflicting base="${base_ref}" mergeable="${mergeable}"
        else
            emit DEBUG pr.skipped \
                "skipped: GitHub has not established whether the branch merges cleanly" \
                reason=mergeable_unknown base="${base_ref}" mergeable="${mergeable}"
        fi
        return
    fi

    local why="" why_code=""
    if [[ "${has_review}" == 0 ]]; then
        why="no Copilot review yet"
        why_code=never_reviewed
    elif [[ "${unresolved}" != 0 ]]; then
        emit DEBUG pr.skipped "skipped: Copilot threads are still unresolved" \
            reason=unresolved_threads \
            unresolved_threads#="${unresolved}" copilot_threads#="${threads}"
        return
    elif [[ "${new_work}" == 0 ]]; then
        case "${basis}" in
            rewritten)
                emit DEBUG pr.skipped \
                    "skipped: the reviewed commit is not among the commits examined and nothing was authored after it, so this is a restack or an amend rather than new work" \
                    reason=rewritten_without_new_work basis="${basis}" \
                    reviewed_commit="${reviewed_oid}" last_review_at="${last_review_at}" \
                    commit_total#="${commit_total}" \
                    rewrite_triggers_review#="${REWRITE_TRIGGERS_REVIEW}"
                ;;
            *)
                emit DEBUG pr.skipped \
                    "skipped: no non-merge commit added since the review" \
                    reason=no_new_commits basis="${basis}" \
                    reviewed_commit="${reviewed_oid}"
                ;;
        esac
        return
    else
        describe_basis "${basis}" "${threads}" "${new_count}" "${reviewed_oid}" \
            "${new_oid}" "${new_date}" "${last_review_at}" "${commit_total}"
        why="${WHY}"
        why_code="${WHY_CODE}"
    fi

    # The outcome is known before anything is logged, so a deferred PR does not
    # leave a "due for a review" line dangling with no resolution under it. The
    # reason it was due rides along as attributes on whichever outcome event
    # fires, so one event fully describes one decision.
    local rc=0
    request_review "${pr_id}" || rc=$?
    report_request_outcome "${rc}" schedule "${marker}" "${head_oid}" \
        reason="${why_code}" \
        detail="${why}" \
        basis="${basis}" \
        head="${head_oid}" \
        copilot_threads#="${threads}" \
        new_non_merge_count#="${new_count}" \
        commit_total#="${commit_total}" \
        newest_commit="${new_oid}" \
        reviewed_commit="${reviewed_oid}" \
        last_review_at="${last_review_at}" || true
}

# ---------------------------------------------------------------------------
# Per-repo handling
# ---------------------------------------------------------------------------
# One shape for the two early stops that are a budget working as intended: the run
# deadline and the request cap. The read-failure breaker emits reads.halted instead,
# because it is a failure rather than a budget, but it carries the same keys so one
# dashboard reads either. Path-specific extras trail.
report_repo_stopped() { # <message> <reason> <inspected> <total> [attrs...]
    local message="$1" reason="$2" inspected="$3" total="$4"
    shift 4
    local remaining=$((total - inspected))
    ((remaining < 0)) && remaining=0
    emit WARNING repo.stopped "${message}" \
        reason="${reason}" inspected#="${inspected}" total#="${total}" \
        remaining#="${remaining}" "$@"
}

# Takes the owner and the name already split and already shape-checked: that happens
# once at the top level, because the state path is derived from them before this is
# reached.
process_repo() { # <owner> <name>
    local owner="$1" name="$2" base="" page="" cursor="" numbers="" n="" \
        read_class="" remaining=0
    ctx_repo="${owner}/${name}"
    ctx_pr=""

    # Every open PR, however many there are. The list is cheap (100 numbers per
    # call) next to the per-PR query that follows, and a cap here would leave
    # the tail of a busy repo permanently unexamined rather than merely late.
    local pr_numbers=()
    if [[ -n "${only_pr}" ]]; then
        pr_numbers=("${only_pr}")
        base="${base_override:-}"
        if [[ -z "${base}" ]]; then
            if ! page="$(gql "${Q_REPO_PRS}" -f owner="${owner}" -f name="${name}")"; then
                emit ERROR repo.read_failed "cannot read the repository" \
                    error="$(error_summary "$(last_error)")"
                diagnose_access "${owner}" "${name}" "$(last_error)"
                exit_status=1
                return
            fi
            base="$(jq -r '.data.repository.defaultBranchRef.name // ""' <<<"${page}")"
        fi
    else
        while :; do
            if [[ -z "${cursor}" ]]; then
                page="$(gql "${Q_REPO_PRS}" -f owner="${owner}" -f name="${name}")" || {
                    emit ERROR repo.list_failed "cannot list pull requests" \
                        error="$(error_summary "$(last_error)")"
                    diagnose_access "${owner}" "${name}" "$(last_error)"
                    exit_status=1
                    return
                }
            else
                page="$(gql "${Q_REPO_PRS}" -f owner="${owner}" -f name="${name}" -f cursor="${cursor}")" || {
                    emit ERROR repo.list_failed "cannot list pull requests" \
                        error="$(error_summary "$(last_error)")" page=subsequent
                    exit_status=1
                    return
                }
            fi
            # Guarded like has_next below, and for the reason its comment gives: a
            # bare substitution here propagates a jq failure out of the script through
            # the ERR trap, with GitHub's raw output on stderr and no event naming the
            # repository.
            if [[ -z "${base}" ]]; then
                base="${base_override:-$(jq -r '.data.repository.defaultBranchRef.name // ""' <<<"${page}" 2>/dev/null || true)}"
            fi
            if ! numbers="$(jq -r '.data.repository.pullRequests.nodes[]?.number' <<<"${page}" 2>/dev/null)"; then
                emit ERROR repo.list_failed \
                    "the pull request list could not be parsed, so this repository is skipped" \
                    error="unreadable pullRequests payload" page=parse
                exit_status=1
                return
            fi
            for n in ${numbers}; do
                pr_numbers+=("${n}")
            done
            # Tested positively, against both literals: a jq failure, a null or a
            # second document on the stream must not read as "no more pages" and
            # truncate a busy repo silently.
            local has_next
            has_next="$(jq -r '.data.repository.pullRequests.pageInfo.hasNextPage' <<<"${page}" 2>/dev/null || true)"
            case "${has_next}" in
                true)
                    cursor="$(jq -r '.data.repository.pullRequests.pageInfo.endCursor // ""' <<<"${page}" 2>/dev/null || true)"
                    # An empty cursor would send the next iteration down the
                    # first-page branch and page one forever.
                    [[ -n "${cursor}" ]] || {
                        emit ERROR repo.list_failed \
                            "more pull requests follow but no cursor came back, so the list is incomplete; treating it as the end" \
                            error="empty endCursor" page=pagination
                        exit_status=1
                        break
                    }
                    ;;
                false) break ;;
                *)
                    emit ERROR repo.list_failed \
                        "could not tell whether more pull requests follow, so the list may be incomplete; treating it as the end" \
                        error="unexpected hasNextPage: ${has_next:-empty}" page=pagination
                    exit_status=1
                    break
                    ;;
            esac
        done
    fi

    [[ -z "${base}" ]] && {
        emit ERROR repo.no_base_branch "could not determine the base branch"
        exit_status=1
        return
    }

    local total_prs=${#pr_numbers[@]} started=${SECONDS}
    other_base_skips=0
    emit INFO repo.start "inspecting open pull requests" \
        base="${base}" open_prs#="${total_prs}"

    # The deployment budgeted the GraphQL quota at EXPECTED_OPEN_PRS, and reads are most of
    # what a run spends, so a repository that has outgrown that figure spends more than the
    # fleet was sized for. Said once per run, at WARNING, because it is the only moment
    # anything holds both numbers: the declared one comes from jobs.json, which the bot never
    # reads, and the true one is not known until the list has been paged. Only under-declaring
    # matters, so an over-declaration is silent.
    if [[ -n "${EXPECTED_OPEN_PRS}" ]] && ((total_prs > EXPECTED_OPEN_PRS)); then
        emit WARNING repo.more_prs_than_expected \
            "this repository has ${total_prs} open pull requests, past the ${EXPECTED_OPEN_PRS} the deployment budgets the API quota at, so the fleet is spending more than it was sized for" \
            open_prs#="${total_prs}" expected_open_prs#="${EXPECTED_OPEN_PRS}" \
            over_by#="$((total_prs - EXPECTED_OPEN_PRS))" \
            remedy=raise_expected_open_prs
    fi

    # Each PR is decided as soon as it is fetched, so output starts immediately
    # rather than after the last fetch. Nothing has to be learned from the repo
    # first: gh resolves the reviewer at request time, so there is no id to
    # discover and no reason to defer a decision.
    #
    # Deliberately unguarded: inside a fresh mktemp -d, this fails only if the
    # filesystem is full or read-only, and there is no useful local recovery from
    # that. The ERR trap is its handler, which is what `set -E` is for - it reports
    # run.aborted and the exit trap still frees the lock.
    local dir="${TMPDIR_RUN}/${owner}-${name}" out="" file="" idx=0
    mkdir -p "${dir}"

    for n in "${pr_numbers[@]}"; do
        # Stopping on our own terms beats being killed by the platform: a
        # SIGKILL mid-run costs the lock for the rest of its TTL, which is two
        # further ticks, on top of this one.
        if run_deadline_reached; then
            stop_scanning=true
            stop_reason=run_deadline
            report_repo_stopped \
                "stopping early: the run deadline of ${RUN_DEADLINE_SECONDS}s is reached, so the remaining PRs are left to the next run" \
                run_deadline "${idx}" "${total_prs}" \
                deadline_seconds#="${RUN_DEADLINE_SECONDS}" \
                elapsed_seconds#="${SECONDS}"
            break
        fi

        idx=$((idx + 1))
        ctx_pr="${n}"
        emit DEBUG pr.fetching "fetching" index#="${idx}" total#="${total_prs}"
        ctx_pr=""

        file="${dir}/pr-${n}.json"
        # Counted here rather than inside gql(), which runs in a $( ) subshell
        # where any variable it sets is discarded on return.
        if ! out="$(gql "${Q_PR}" -f owner="${owner}" -f name="${name}" -F number="${n}")"; then
            consecutive_read_failures=$((consecutive_read_failures + 1))
            read_class="$(classify_failure "$(last_error)")"
            ctx_pr="${n}"
            # Classified like a failed request, and for the same reason: the exit
            # status is documented to mean "a PR hit a permanent error", so one 502 in
            # a sweep of hundreds must not make the whole execution report failure.
            # The breaker below is what turns a run of them into a loud one.
            if [[ "${read_class}" == transient ]]; then
                transients=$((transients + 1))
                emit WARNING pr.read_failed \
                    "transient failure reading the pull request, will retry on the next run" \
                    error="$(error_summary "$(last_error)")" \
                    failure_class=transient retryable#=true \
                    consecutive_read_failures#="${consecutive_read_failures}"
                [[ "${TRANSIENT_FAILURES_ARE_ERRORS}" == true ]] && exit_status=1
            else
                emit ERROR pr.read_failed "cannot read the pull request" \
                    error="$(error_summary "$(last_error)")" \
                    failure_class=permanent retryable#=false \
                    consecutive_read_failures#="${consecutive_read_failures}"
                exit_status=1
            fi
            ctx_pr=""
            # Each failed read has already cost three attempts and nine seconds
            # of sleeping. Walking a whole repo that way outlasts any sane task
            # timeout, so a degraded GitHub ends the sweep instead.
            if ((consecutive_read_failures >= MAX_CONSECUTIVE_READ_FAILURES)); then
                stop_scanning=true
                stop_reason=read_failures
                # ERROR and exit 1 whatever the class of the individual failures.
                # Abandoning the sweep means work the run was asked to do was not
                # done, which somebody should see even when every cause was a blip.
                exit_status=1
                remaining=$((total_prs - idx))
                ((remaining < 0)) && remaining=0
                # Its own event rather than repo.stopped, because this is the only
                # early stop that is an error rather than a budget working as
                # intended. It carries repo.stopped's key set so one dashboard can
                # read either.
                emit ERROR reads.halted \
                    "stopping the sweep after consecutive read failures; GitHub looks unhealthy, so the remaining PRs are left to the next run" \
                    reason=read_failures \
                    consecutive_read_failures#="${consecutive_read_failures}" \
                    threshold#="${MAX_CONSECUTIVE_READ_FAILURES}" \
                    inspected#="${idx}" total#="${total_prs}" \
                    remaining#="${remaining}"
                break
            fi
            continue
        fi
        # One pass, not two: `jq -ce` exits 1 when its output is null, so the
        # extraction and the "does this PR exist" check are the same call. -c
        # because the file is only ever read back by jq, and pretty-printing it
        # doubles what Cloud Run's in-memory filesystem has to hold.
        if ! jq -ce '.data.repository.pullRequest' <<<"${out}" >"${file}" 2>/dev/null; then
            ctx_pr="${n}"
            # Names what was observed, not a cause. The same guard fires for a PR that
            # is gone, for a repository renamed or deleted mid-sweep, and for any
            # response that is not the expected shape. During a sweep the numbers come
            # from the list call moments earlier, so "no such PR" is the least likely
            # of the three.
            emit ERROR pr.read_unexpected \
                "the response carried no pullRequest object: the PR is gone, or the repository was renamed mid-run" \
                reason=no_pull_request_in_payload \
                repository_present#="$(jq -c 'if .data.repository == null then false else true end' <<<"${out}" 2>/dev/null || printf null)"
            ctx_pr=""
            exit_status=1
            continue
        fi
        consecutive_read_failures=0
        decide_pr "${owner}" "${name}" "${base}" "${file}"

        # Once the budget is gone there is nothing left to do with the
        # remaining PRs but fetch them and defer them, at one API call each, so
        # stop and let the next run start from the top. Ordering is by recent
        # activity, and a PR that gets its request drops out of contention on
        # the following run, so a backlog drains rather than starving the tail.
        if requests_exhausted; then
            stop_scanning=true
            if ((total_prs - idx > 0)); then
                report_repo_stopped "stopping early: $(budget_reason)" \
                    "$(budget_reason_code)" "${idx}" "${total_prs}" \
                    limit#="${MAX_REQUESTS_PER_RUN}"
            fi
            break
        fi

        # A heartbeat for non-verbose runs, which are otherwise silent for every
        # PR that needs no action.
        if [[ "${verbose}" != true ]] && ((PROGRESS_EVERY > 0)) &&
            ((idx % PROGRESS_EVERY == 0)) && ((idx < total_prs)); then
            emit INFO repo.progress "still going" \
                inspected#="${idx}" total#="${total_prs}" \
                elapsed_seconds#="$((SECONDS - started))"
        fi
    done

    requests_exhausted && stop_scanning=true
    ctx_pr=""
    emit INFO repo.done "finished with this repository" \
        inspected#="${idx}" total#="${total_prs}" \
        duration_seconds#="$((SECONDS - started))"
    # Every PR skipped for the base branch means --base names something no PR
    # targets, which otherwise looks exactly like a healthy run with nothing to do
    # and is invisible without --verbose.
    if ((idx > 0 && other_base_skips == idx)); then
        emit WARNING repo.no_matching_base \
            "every open pull request targets a different branch, so nothing can ever be requested here; check the --base value" \
            reason=base_matches_nothing expected_base="${base}" \
            inspected#="${idx}"
    fi
    ctx_repo=""
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# Debug shortcut: evaluate a saved pullRequest object and print the outcome.
if [[ -n "${explain_file}" ]]; then
    require_binaries jq
    parse_copilot_logins
    viewer="${VIEWER_LOGIN:-xrplf-bot}"
    MENTION_SINCE="${MENTION_SINCE:-1970-01-01T00:00:00Z}"
    printf 'id\tnumber\tdraft\tbase\thead\thas_review\tpending\tthreads\tunresolved\treviewed_head\tnew_work\tbasis\tnew_count\tnew_oid\tnew_date\tlast_review\treviewed_oid\tstate\tcommit_total\tmergeable\n'
    jq -r "${jq_args[@]}" "${JQ_DECIDE}" "${explain_file}"
    printf -- '--- mentions (id, kind, createdAt, author) ---\n'
    jq -r "${jq_args[@]}" --arg viewer "${viewer}" --arg since "${MENTION_SINCE}" \
        "${JQ_MENTIONS}" "${explain_file}"
    exit 0
fi

# The hooks bot_start calls. Checked after require_binaries, because parse_copilot_logins
# needs jq: an invalid value would otherwise fail every per-PR evaluation instead of being
# reported once, here.
# shellcheck disable=SC2329 # Called by bot_start, which shellcheck cannot see into.
bot_preflight() { parse_copilot_logins; }

# shellcheck disable=SC2329
bot_after_lock() { MENTION_SINCE="$(date_days_ago "${MENTION_MAX_AGE_DAYS}")"; }

# shellcheck disable=SC2329
abort_attrs() { printf 'requests_filed#=%s\n' "${requests_made}"; }

bot_start

emit INFO run.start "copilot-review-bot starting" \
    version="${VERSION}" viewer="${viewer}" dry_run#="${dry_run}" \
    reviewer="${REVIEWER}" reviewer_field="${REVIEWER_FIELD}" \
    handle="${MENTION_HANDLE}" mention_since="${MENTION_SINCE}" \
    repo="${owner}/${name}" max_requests#="${MAX_REQUESTS_PER_RUN}" \
    rewrite_triggers_review#="${REWRITE_TRIGGERS_REVIEW}" \
    state_dir="${STATE_DIR}" \
    state_backend="$(state_backend_name)"

process_repo "${owner}" "${name}"

# Explicitly here, rather than only in the exit trap, so that a failure to store
# the markers is reflected in the exit status instead of arriving after it.
state_save || true

# A dry run walks every PR, because the request cap never moves for it (see
# requests_exhausted), so would_request is the whole outstanding backlog rather than a
# prediction of the next run. This is the part of that backlog a real run would actually
# file before the cap stopped it, which is the number somebody reading a dry run is
# usually after. Reported alongside rather than instead of the total: the total answers
# "how far behind are we", and this answers "what happens next tick".
would_next=$((would_request < MAX_REQUESTS_PER_RUN ? would_request : MAX_REQUESTS_PER_RUN))

# The message has to agree with the severity: a run that is about to be logged at
# ERROR must not open with the word "done".
if [[ "${dry_run}" == true ]]; then
    summary="done: ${would_request} review request(s) would be filed"
    # Only when the two differ. "25 would be filed, 25 of them on the next run" is noise.
    ((would_request > MAX_REQUESTS_PER_RUN)) &&
        summary+=", ${would_next} of them on the next run"
elif ((exit_status != 0)); then
    summary="finished with errors: ${requests_made} review request(s) filed"
else
    summary="done: ${requests_made} review request(s) filed"
fi
((deferrals > 0)) && summary+=", ${deferrals} deferred to the next run"
((transients > 0)) && summary+=", ${transients} transient failure(s) to retry"
[[ "${requests_halted}" == true ]] && summary+=", requests halted early ($(budget_reason_code))"
# A run that stopped short always says why.
[[ "${stop_scanning}" == true && "${requests_halted}" != true ]] &&
    summary+=", stopped early ($(budget_reason))"

emit "$(if ((exit_status != 0)); then printf ERROR; else printf INFO; fi)" \
    run.done "${summary}" \
    requests_filed#="${requests_made}" requests_attempted#="${request_attempts}" \
    would_file#="${would_request}" would_file_next_run#="${would_next}" \
    deferred#="${deferrals}" transient_failures#="${transients}" \
    mention_writes#="${mention_writes}" \
    requests_halted#="${requests_halted}" halt_reason="${halt_reason:-none}" \
    deadline_reached#="${deadline_hit}" \
    stopped_early#="${stop_scanning}" \
    stop_reason="$(if [[ "${stop_scanning}" == true ]]; then stop_reason_code; else printf none; fi)" \
    dry_run#="${dry_run}" \
    duration_seconds#="${SECONDS}" exit_status#="${exit_status}"
exit "${exit_status}"
