#!/usr/bin/env bash
#
# new-contributor-policy.sh - poll a repository's open pull requests and close the ones
# that break the limits for new contributors.
#
# One process watches one repository. Every run is a fresh poll of its current state, with
# no webhook receiver and no inbound port, so it runs anywhere with outbound HTTPS: a Cloud
# Run job, a cron entry, a systemd timer. The runtime it shares with copilot-review-bot
# (logging, GitHub access, state, locking, startup) is in ../lib.
#
# The rules, the prerequisites and the token permissions live in README.md in this
# directory. usage() prints the block below verbatim as --help.
#
# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
#   new-contributor-policy.sh [options]
#
#   -r, --repo owner/name     The one repository to police. Required, here or in
#                             ${REPO}. There are no positional arguments.
#       --pr N                Only look at this PR number (debugging).
#       --state DIR           Root under which the lock and the comment markers live,
#                             in an <owner>/<name> subdirectory. A gs://bucket URL, with
#                             an optional /prefix, keeps them in Cloud Storage, which is
#                             what Cloud Run needs. Env: STATE_DIR.
#       --max-closes N        Stop the run after N closed pull requests. Default: 10.
#       --log-format FMT      json (default) or text (logfmt, for a terminal).
#   -n, --dry-run             Report what would be closed; change nothing on GitHub and
#                             take no lock.
#   -v, --verbose             Log every PR, including the ones left alone.
#       --version             Print the version and exit.
#   -h, --help                This text.
#
# Exit status: 0 nothing failed, 1 something that should have happened did not, 2
# fatal/usage, 143 or 130 killed by a signal.
# --- end usage ---
#
# shellcheck disable=SC2016  # The GraphQL documents are single-quoted on purpose.
#
# -E matters as much as -e: without errtrace the ERR trap is not inherited into function
# bodies, and almost every command here runs inside one.
set -Eeuo pipefail

# Built from shell builtins only: the prerequisite check has not run yet, so dirname may
# be one of the programs it reports missing.
BOT_DIR="${BASH_SOURCE[0]%/*}"
[[ "${BOT_DIR}" == "${BASH_SOURCE[0]}" ]] && BOT_DIR=.
BOT_DIR="$(cd "${BOT_DIR}" && pwd)"
LIB_DIR="${LIB_DIR:-${BOT_DIR}/../lib}"

# Checked before anything else is sourced, because the rest of lib/ needs bash 4.4.
# shellcheck source=../lib/preamble.sh
. "${LIB_DIR}/preamble.sh"

VERSION="1.0.0"
TOOL_NAME="new-contributor-policy"

# shellcheck source=../lib/config.sh
. "${LIB_DIR}/config.sh"

# ---------------------------------------------------------------------------
# Configuration (all overridable by environment)
# ---------------------------------------------------------------------------
# A contributor with this many merged PRs in the repository, or more, has no limits.
MERGED_PRS_TO_GRADUATE="${MERGED_PRS_TO_GRADUATE:-5}"
# A new contributor's PR must change fewer lines than this (additions plus deletions). The
# limit also keeps new contributors from sending feature amendments, which cannot fit in it.
MAX_CHANGED_LINES="${MAX_CHANGED_LINES:-100}"
# A new contributor may have this many PRs open at a time. The newest ones close first.
MAX_OPEN_PRS="${MAX_OPEN_PRS:-3}"
# A PR with this label is left alone: a maintainer's waiver.
EXEMPT_LABEL="${EXEMPT_LABEL:-policy-exempt}"
# Closes the run may make, in total. Bounds a first run against a repository with a large
# backlog, and GitHub's secondary rate limits. The remaining PRs wait for the next run.
MAX_CLOSES_PER_RUN="${MAX_CLOSES_PER_RUN:-10}"
# Where the comment tells authors to read the rules. Empty: CONTRIBUTING.md on the default
# branch of the repository being policed.
CONTRIBUTING_URL="${CONTRIBUTING_URL:-}"

# What the state object is called. The tool's only state is which PRs it already commented
# on, so that a PR reopened without a fix is closed again without a second comment.
STATE_OBJECT="${STATE_OBJECT:-comments.json}"

only_pr=""
closes_made=0
would_close=0
graduated_skips=0
stop_reason=""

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
        --max-closes)
            need_value "$1" $#
            MAX_CLOSES_PER_RUN="$2"
            shift 2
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
        --version)
            echo "new-contributor-policy.sh ${VERSION}"
            exit 0
            ;;
        -h | --help) usage 0 ;;
        -*) die "unknown option: $1" ;;
        *) die "unexpected argument: $1 (name the repository with --repo owner/name)" ;;
    esac
done

validate_common_config
require_integer MERGED_PRS_TO_GRADUATE "${MERGED_PRS_TO_GRADUATE}"
require_integer MAX_CHANGED_LINES "${MAX_CHANGED_LINES}"
require_integer MAX_OPEN_PRS "${MAX_OPEN_PRS}"
require_integer MAX_CLOSES_PER_RUN "${MAX_CLOSES_PER_RUN}"
[[ -n "${only_pr}" ]] && require_integer --pr "${only_pr}"
require_match EXEMPT_LABEL "${EXEMPT_LABEL}" '^[^[:cntrl:]]+$' "a non-empty label name"

# ---------------------------------------------------------------------------
# GraphQL documents
# ---------------------------------------------------------------------------
# Every field the rules need arrives in the list itself, so a run costs one call per 100
# open PRs and no per-PR query. Oldest first, because that order is what decides which of an
# author's PRs are over the open-PR limit.
Q_OPEN_PRS='
query($owner: String!, $name: String!, $cursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: OPEN, first: 100, after: $cursor,
                 orderBy: {field: CREATED_AT, direction: ASC}) {
      pageInfo { hasNextPage endCursor }
      nodes {
        id
        number
        isDraft
        headRefOid
        additions
        deletions
        authorAssociation
        author { login __typename }
        labels(first: 50) { nodes { name } }
      }
    }
  }
}'

# How many PRs of this author the repository has merged. A search, so it is the one call
# that is not part of the list; it runs only for an author whose PR breaks a limit.
Q_MERGED_COUNT='
query($q: String!) {
  search(query: $q, type: ISSUE, first: 1) { issueCount }
}'

M_COMMENT='
mutation($id: ID!, $body: String!) {
  addComment(input: {subjectId: $id, body: $body}) { clientMutationId }
}'

M_CLOSE='
mutation($id: ID!) {
  closePullRequest(input: {pullRequestId: $id}) { clientMutationId }
}'

# One row per open PR, tab separated: what the script needs to act on it. The skip reason is
# empty when the rules apply. `rank` is the PR's place among the author's open PRs, oldest
# first, counting drafts: the PR at rank MAX_OPEN_PRS or beyond is over the limit.
# The author's association decides who is a maintainer: GitHub reports it as OWNER, MEMBER or
# COLLABORATOR for anyone with a role in the organization or write access to the repository.
JQ_ROWS='
reduce .[] as $p ({seen: {}, rows: []};
    ($p.author.login // "ghost") as $login
    | (.seen[$login] // 0) as $rank
    | .seen[$login] = $rank + 1
    | .rows += [[
        $p.number, $p.id, $p.headRefOid, $login, ($p.additions + $p.deletions), $rank,
        (if $p.isDraft then "draft"
         elif ($p.author.__typename // "User") != "User" then "bot"
         elif ($p.authorAssociation | IN("OWNER", "MEMBER", "COLLABORATOR")) then "maintainer"
         elif (($p.labels.nodes // []) | any(.name == $exempt)) then "exempt"
         else "" end)
      ]])
| .rows[] | map(tostring) | join("\t")'

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
closes_exhausted() {
    ((closes_made >= MAX_CLOSES_PER_RUN))
}

# The page of PRs for one request, to stdout; the cursor of the next page is left in
# ${cursor}, empty on the last page.
cursor=""
read_page() { # <out-file>
    local page
    if [[ -z "${cursor}" ]]; then
        page="$(gql "${Q_OPEN_PRS}" -f owner="${owner}" -f name="${name}")" || return 1
    else
        page="$(gql "${Q_OPEN_PRS}" -f owner="${owner}" -f name="${name}" -f cursor="${cursor}")" || return 1
    fi
    jq '.data.repository.pullRequests.nodes' <<<"${page}" >"$1" || return 1
    # Guarded, because a bare substitution would carry a jq failure out of the script.
    if [[ "$(jq -r '.data.repository.pullRequests.pageInfo.hasNextPage' <<<"${page}" || true)" == true ]]; then
        cursor="$(jq -r '.data.repository.pullRequests.pageInfo.endCursor' <<<"${page}")"
    else
        cursor=""
    fi
}

# Not called inside $( ): a cache written in a subshell would be lost on return.
declare -A MERGED_COUNT=()
fetch_merged_count() { # <login> -> ${MERGED_COUNT[login]}, 1 on failure
    local login="$1" out
    [[ -n "${MERGED_COUNT[${login}]:-}" ]] && return 0
    out="$(gql "${Q_MERGED_COUNT}" -f q="repo:${owner}/${name} is:pr is:merged author:${login}" \
        --jq .data.search.issueCount)" || return 1
    MERGED_COUNT["${login}"]="${out}"
}

contributing_url() {
    printf '%s' "${CONTRIBUTING_URL:-https://github.com/${owner}/${name}/blob/HEAD/CONTRIBUTING.md}"
}

# The comment for one closed PR. Says what to change for each broken limit, and how to
# reopen. Never discouraging: the author is new, and the limits are about review time.
comment_body() { # <changed> <size-over 0|1> <cap-over 0|1>
    local changed="$1" size_over="$2" cap_over="$3"
    printf 'Thanks for the PR. We limit PRs from new contributors (fewer than %s merged PRs) so that reviewers can keep up. See [CONTRIBUTING.md](%s).\n\n' \
        "${MERGED_PRS_TO_GRADUATE}" "$(contributing_url)"
    if [[ "${size_over}" == 1 ]]; then
        printf -- '- This PR changes %s lines. New contributors send PRs under %s changed lines. Please push a smaller change, or split this into several PRs, then reopen this PR. For example, send shared helpers and tests first, then one PR per transactor.\n' \
            "${changed}" "${MAX_CHANGED_LINES}"
    fi
    if [[ "${cap_over}" == 1 ]]; then
        printf -- '- You already have %s open PRs. New contributors may have %s open at a time. Please reopen this PR after one of your open PRs is merged or closed.\n' \
            "${MAX_OPEN_PRS}" "${MAX_OPEN_PRS}"
    fi
    printf '\nThis PR is closed for now. You can reopen it as soon as it meets the limits. A maintainer can also add the `%s` label to waive them.\n' \
        "${EXEMPT_LABEL}"
}

# Comments (once per PR, head commit and set of broken limits), then closes. A PR reopened
# with nothing changed is closed again without a second comment.
close_pr() { # <number> <id> <head> <changed> <size-over> <cap-over>
    local number="$1" id="$2" head="$3" changed="$4" size_over="$5" cap_over="$6"
    local key stamp reasons=""
    key="$(marker_key "${owner}" "${name}" "${number}")"
    [[ "${size_over}" == 1 ]] && reasons+="size"
    [[ "${cap_over}" == 1 ]] && reasons+="${reasons:+,}open_prs"
    stamp="${head}:${reasons}"

    if [[ "${dry_run}" == true ]]; then
        would_close=$((would_close + 1))
        emit INFO pr.would_close "would close: ${reasons}" \
            changed_lines#="${changed}" reasons="${reasons}"
        return 0
    fi

    if ! marker_matches "${key}" "${stamp}"; then
        if ! gql_mutate "${M_COMMENT}" -f id="${id}" \
            -f body="$(comment_body "${changed}" "${size_over}" "${cap_over}")"; then
            report_close_failure "comment" "${number}"
            return 1
        fi
        marker_write "${key}" "${stamp}"
    fi
    if ! gql_mutate "${M_CLOSE}" -f id="${id}"; then
        report_close_failure "close" "${number}"
        return 1
    fi
    closes_made=$((closes_made + 1))
    consecutive_permanents=0
    emit INFO pr.closed "closed: ${reasons}" \
        changed_lines#="${changed}" reasons="${reasons}" head="${head}"
}

report_close_failure() { # <step> <number>
    local class
    class="$(classify_failure "$(last_error)")"
    emit ERROR pr.close_failed "could not ${1} the PR" \
        step="${1}" error="$(error_summary "$(last_error)")" failure_class="${class}"
    if [[ "${class}" == transient ]]; then
        transients=$((transients + 1))
        [[ "${TRANSIENT_FAILURES_ARE_ERRORS}" == true ]] && exit_status=1
    else
        consecutive_permanents=$((consecutive_permanents + 1))
        exit_status=1
    fi
}

# ---------------------------------------------------------------------------
# Per-repo handling
# ---------------------------------------------------------------------------
process_repo() {
    ctx_repo="${owner}/${name}"
    ctx_pr=""
    local all="${TMPDIR_RUN}/prs.json" part="${TMPDIR_RUN}/page.json" rows="${TMPDIR_RUN}/rows.tsv"

    printf '[]' >"${all}"
    cursor=""
    while :; do
        if ! read_page "${part}"; then
            emit ERROR repo.list_failed "cannot list pull requests" \
                error="$(error_summary "$(last_error)")"
            diagnose_access "${owner}" "${name}" "$(last_error)"
            exit_status=1
            return
        fi
        jq -s '.[0] + .[1]' "${all}" "${part}" >"${all}.new" && mv "${all}.new" "${all}"
        [[ -z "${cursor}" ]] && break
    done

    local total
    total="$(jq 'length' "${all}")"
    emit INFO repo.start "inspecting ${total} open pull request(s)" open_prs#="${total}"
    if [[ -n "${EXPECTED_OPEN_PRS}" ]] && ((total > EXPECTED_OPEN_PRS)); then
        emit WARNING repo.more_prs_than_expected \
            "the repository has more open PRs than the deployment's quota was budgeted for" \
            open_prs#="${total}" expected#="${EXPECTED_OPEN_PRS}"
    fi

    jq -r --arg exempt "${EXEMPT_LABEL}" "${JQ_ROWS}" "${all}" >"${rows}"

    local number id head login changed rank skip size_over cap_over merged
    while IFS=$'\t' read -r number id head login changed rank skip; do
        [[ -z "${number}" ]] && continue
        [[ -n "${only_pr}" && "${number}" != "${only_pr}" ]] && continue
        ctx_pr="${number}"
        if run_deadline_reached; then
            stop_reason=run_deadline
            stop_scanning=true
            break
        fi
        if [[ -n "${skip}" ]]; then
            emit DEBUG pr.skipped "left alone: ${skip}" reason="${skip}" author="${login}"
            continue
        fi
        size_over=0
        cap_over=0
        ((changed >= MAX_CHANGED_LINES)) && size_over=1
        ((rank >= MAX_OPEN_PRS)) && cap_over=1
        if ((size_over + cap_over == 0)); then
            emit DEBUG pr.ok "within the limits" author="${login}" \
                changed_lines#="${changed}" open_rank#="$((rank + 1))"
            continue
        fi

        # The count is fetched only now: an author whose PRs are all within the limits never
        # needs it. Ceiling: one search per offending author per run, which is a few points.
        if ! fetch_merged_count "${login}"; then
            emit ERROR pr.read_failed "cannot count the author's merged PRs" \
                author="${login}" error="$(error_summary "$(last_error)")"
            exit_status=1
            continue
        fi
        merged="${MERGED_COUNT[${login}]}"
        if ((merged >= MERGED_PRS_TO_GRADUATE)); then
            graduated_skips=$((graduated_skips + 1))
            emit DEBUG pr.skipped "left alone: graduated" reason=graduated \
                author="${login}" merged_prs#="${merged}"
            continue
        fi

        if closes_exhausted; then
            emit WARNING run.close_cap "the run limit of ${MAX_CLOSES_PER_RUN} closes is reached; the rest wait for the next run" \
                reason=run_limit
            stop_reason=run_limit
            stop_scanning=true
            break
        fi
        if ((consecutive_permanents >= MAX_CONSECUTIVE_PERMANENT)); then
            emit ERROR run.halted "stopping after repeated permanent failures, which usually means the token cannot close PRs here" \
                reason=permanent_failures
            stop_reason=permanent_failures
            stop_scanning=true
            break
        fi
        close_pr "${number}" "${id}" "${head}" "${changed}" "${size_over}" "${cap_over}" || true
    done <"${rows}"
    ctx_pr=""
    ctx_repo=""
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
# shellcheck disable=SC2329 # Called by bot_start, which shellcheck cannot see into.
abort_attrs() { printf 'closed#=%s\n' "${closes_made}"; }

bot_start

emit INFO run.start "new-contributor-policy starting" \
    version="${VERSION}" viewer="${viewer}" dry_run#="${dry_run}" \
    repo="${owner}/${name}" max_closes#="${MAX_CLOSES_PER_RUN}" \
    merged_prs_to_graduate#="${MERGED_PRS_TO_GRADUATE}" \
    max_changed_lines#="${MAX_CHANGED_LINES}" max_open_prs#="${MAX_OPEN_PRS}" \
    state_dir="${STATE_DIR}" state_backend="$(state_backend_name)"

process_repo

state_save || true

if [[ "${dry_run}" == true ]]; then
    summary="done: ${would_close} PR(s) would be closed"
elif ((exit_status != 0)); then
    summary="finished with errors: ${closes_made} PR(s) closed"
else
    summary="done: ${closes_made} PR(s) closed"
fi
((transients > 0)) && summary+=", ${transients} transient failure(s) to retry"
[[ "${stop_scanning}" == true ]] && summary+=", stopped early (${stop_reason})"

emit "$(if ((exit_status != 0)); then printf ERROR; else printf INFO; fi)" \
    run.done "${summary}" \
    closed#="${closes_made}" would_close#="${would_close}" \
    graduated#="${graduated_skips}" transient_failures#="${transients}" \
    stopped_early#="${stop_scanning}" \
    stop_reason="$(if [[ "${stop_scanning}" == true ]]; then printf '%s' "${stop_reason}"; else printf none; fi)" \
    dry_run#="${dry_run}" duration_seconds#="${SECONDS}" exit_status#="${exit_status}"
exit "${exit_status}"
