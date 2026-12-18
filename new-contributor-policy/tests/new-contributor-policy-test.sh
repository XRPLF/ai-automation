#!/usr/bin/env bash
#
# new-contributor-policy-test.sh - drive new-contributor-policy.sh end to end against a stub
# gh, and assert on the calls it made and the events it logged.
#
# No token, network or bucket is needed. The stub answers the bot's GraphQL documents from
# files in a per-scenario directory, and records every mutation.
#
# Usage: ./new-contributor-policy-test.sh [path-to-new-contributor-policy.sh]
set -uo pipefail

SUITE_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../tests/test-lib.sh
. "${SUITE_DIR}/../../tests/test-lib.sh"

BOT="$(resolve_bot "${SUITE_DIR}/.." "${1:-}")"
require_tools jq flock
TOOL_PATH="$(build_tool_path flock)"

ROOT="$(mktemp -d)"
trap 'rm -rf "${ROOT}"' EXIT

# ---------------------------------------------------------------------------
# The stub gh. One line per mutation in calls.log, answers from ${FAKE_DIR}.
# ---------------------------------------------------------------------------
BIN="${ROOT}/bin"
mkdir -p "${BIN}"
cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
D="${FAKE_DIR}"
[[ "${1:-}" == auth ]] && exit 0
query=""; id=""; body=""; q=""; cursor=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -f | -F)
            case "${2%%=*}" in
                query) query="${2#*=}" ;;
                id) id="${2#*=}" ;;
                body) body="${2#*=}" ;;
                q) q="${2#*=}" ;;
                cursor) cursor="${2#*=}" ;;
            esac
            shift 2
            ;;
        *) shift ;;
    esac
done
case "${query}" in
    *"viewer { login }"*) printf 'xrplf-bot\n' ;;
    *"pullRequests(states: OPEN"*)
        printf 'list\t%s\n' "${cursor:-first}" >>"${D}/calls.log"
        if [[ -f "${D}/fail-list" ]]; then cat "${D}/fail-list" >&2; exit 1; fi
        cat "${D}/page-${cursor:-first}.json"
        ;;
    *"search(query"*)
        login="${q##*author:}"
        printf 'search\t%s\n' "${login}" >>"${D}/calls.log"
        printf '%s\n' "$(cat "${D}/merged-${login}" 2>/dev/null || echo 0)"
        ;;
    *addComment*)
        printf 'comment\t%s\t%s\n' "${id}" "${body}" >>"${D}/calls.log"
        if [[ -f "${D}/fail-comment" ]]; then cat "${D}/fail-comment" >&2; exit 1; fi
        printf '{"data":{"addComment":{"clientMutationId":null}}}\n'
        ;;
    *closePullRequest*)
        printf 'close\t%s\n' "${id}" >>"${D}/calls.log"
        if [[ -f "${D}/fail-close" ]]; then cat "${D}/fail-close" >&2; exit 1; fi
        printf '{"data":{"closePullRequest":{"clientMutationId":null}}}\n'
        ;;
    *) echo "stub gh: unrecognized query" >&2; exit 1 ;;
esac
STUB
chmod +x "${BIN}/gh"

# pr <number> <author> <association> <additions> <deletions> [draft|bot|label:NAME]...
# One node of the list, shaped like the GraphQL answer.
pr() {
    local n="$1" login="$2" assoc="$3" add="$4" del="$5" draft=false type=User labels='[]'
    shift 5
    local x
    for x in "$@"; do
        case "${x}" in
            draft) draft=true ;;
            bot) type=Bot ;;
            label:*) labels="$(jq -c --arg l "${x#label:}" '. + [{name: $l}]' <<<"${labels}")" ;;
        esac
    done
    jq -nc --argjson n "${n}" --arg login "${login}" --arg assoc "${assoc}" \
        --argjson add "${add}" --argjson del "${del}" --argjson draft "${draft}" \
        --arg type "${type}" --argjson labels "${labels}" \
        '{id: ("PR_\($n)"), number: $n, isDraft: $draft, headRefOid: "sha\($n)",
          additions: $add, deletions: $del, authorAssociation: $assoc,
          author: {login: $login, __typename: $type}, labels: {nodes: $labels}}'
}

# page <pr-json>... -> the first (and only) page.
page() { # <next-cursor-or-empty> <pr-json>...
    local next="$1"
    shift
    jq -sc --arg next "${next}" \
        '{data: {repository: {pullRequests: {
            pageInfo: {hasNextPage: ($next != ""), endCursor: (if $next == "" then null else $next end)},
            nodes: .}}}}' < <(printf '%s\n' "$@")
}

# scenario <name> -> a fresh FAKE_DIR in ${D}, with an empty state directory.
scenario() {
    current="$1"
    D="${ROOT}/${current// /-}"
    rm -rf "${D}"
    mkdir -p "${D}/state"
    : >"${D}/calls.log"
    printf '\n== %s ==\n' "${current}"
}

# run_bot [args...] -> ${rc}; events in ${D}/out.log
run_bot() {
    rc=0
    env -i PATH="${BIN}:${TOOL_PATH}" HOME="${D}" FAKE_DIR="${D}" GH_TOKEN=stub \
        STATE_DIR="${D}/state" GH_TIMEOUT=0 GH_RETRY_BASE_SECONDS=0 SLEEP_BETWEEN_MUTATIONS=0 \
        ${RUN_ENV[@]+"${RUN_ENV[@]}"} \
        "${BASH}" "${BOT}" --repo XRPLF/xrpld "$@" >"${D}/out.log" 2>"${D}/err.log" || rc=$?
    LAST_LOG="${D}/out.log"
}
RUN_ENV=()

closed() { calls "${D}/calls.log" close; }
commented() { calls "${D}/calls.log" comment; }

# ---------------------------------------------------------------------------
scenario "a new author's PR is judged by its size"
{
    page "" "$(pr 1 alice NONE 90 9)" "$(pr 2 bob NONE 90 10)"
} >"${D}/page-first.json"
run_bot
assert_eq "exit status" 0 "${rc}"
assert_eq "99 changed lines is left alone" 0 "$(grep -c $'^close\tPR_1$' "${D}/calls.log" || true)"
assert_eq "100 changed lines is closed" 1 "$(grep -c $'^close\tPR_2$' "${D}/calls.log" || true)"
assert_eq "with one comment" 1 "$(commented)"
assert_contains "the comment says how to reopen" "reopen" "$(cat "${D}/calls.log")"
assert_contains "and names the limit" "100 changed lines" "$(cat "${D}/calls.log")"
assert_eq "pr.closed was logged once" 1 "$(events "${D}/out.log" '.event == "pr.closed"')"
assert_eq "run.done is INFO" 1 "$(events "${D}/out.log" '.event == "run.done" and .severity == "INFO" and .closed == 1')"
assert_log_shape "${D}/out.log" "log"

# ---------------------------------------------------------------------------
scenario "an experienced author has no limits"
printf '5\n' >"${D}/merged-carol"
page "" "$(pr 3 carol NONE 900 100)" >"${D}/page-first.json"
run_bot
assert_eq "exit status" 0 "${rc}"
assert_eq "nothing was closed" 0 "$(closed)"
assert_eq "the merged count was asked once" 1 "$(calls "${D}/calls.log" search)"

printf '4\n' >"${D}/merged-carol"
run_bot
assert_eq "four merged PRs is still new" 1 "$(closed)"

# ---------------------------------------------------------------------------
scenario "maintainers, bots, drafts and waived PRs are left alone"
page "" \
    "$(pr 1 m1 MEMBER 900 0)" "$(pr 2 m2 OWNER 900 0)" "$(pr 3 m3 COLLABORATOR 900 0)" \
    "$(pr 4 bot1 NONE 900 0 bot)" "$(pr 5 d1 NONE 900 0 draft)" \
    "$(pr 6 w1 NONE 900 0 label:policy-exempt)" >"${D}/page-first.json"
run_bot
assert_eq "exit status" 0 "${rc}"
assert_eq "nothing was closed" 0 "$(closed)"
assert_eq "no search was needed" 0 "$(calls "${D}/calls.log" search)"

# ---------------------------------------------------------------------------
scenario "the newest PRs over the open-PR limit are closed"
page "" "$(pr 1 dave NONE 5 0)" "$(pr 2 dave NONE 5 0)" "$(pr 3 dave NONE 5 0)" \
    "$(pr 4 dave NONE 5 0)" "$(pr 5 dave NONE 5 0)" >"${D}/page-first.json"
run_bot
assert_eq "two were closed" 2 "$(closed)"
assert_eq "the fourth" 1 "$(grep -c $'^close\tPR_4$' "${D}/calls.log" || true)"
assert_eq "and the fifth" 1 "$(grep -c $'^close\tPR_5$' "${D}/calls.log" || true)"
assert_eq "the merged count is fetched once per author" 1 "$(calls "${D}/calls.log" search)"
assert_contains "the comment names the open-PR limit" "3 open PRs" "$(cat "${D}/calls.log")"

# ---------------------------------------------------------------------------
scenario "pages are followed"
page "c1" "$(pr 1 erin NONE 500 0)" >"${D}/page-first.json"
page "" "$(pr 2 erin NONE 500 0)" >"${D}/page-c1.json"
run_bot
assert_eq "both pages were read" 2 "$(calls "${D}/calls.log" list)"
assert_eq "and both PRs closed" 2 "$(closed)"

# ---------------------------------------------------------------------------
scenario "a dry run changes nothing"
page "" "$(pr 1 frank NONE 500 0)" >"${D}/page-first.json"
run_bot --dry-run
assert_eq "exit status" 0 "${rc}"
assert_eq "nothing was closed" 0 "$(closed)"
assert_eq "nothing was commented" 0 "$(commented)"
assert_eq "pr.would_close was logged" 1 "$(events "${D}/out.log" '.event == "pr.would_close"')"
assert_eq "no lock was taken" 0 "$(find "${D}/state" -name lock | wc -l | tr -d ' ')"

# ---------------------------------------------------------------------------
scenario "a PR reopened unchanged is closed again without a second comment"
page "" "$(pr 1 gina NONE 500 0)" >"${D}/page-first.json"
run_bot
run_bot
assert_eq "closed twice" 2 "$(closed)"
assert_eq "commented once" 1 "$(commented)"

page "" "$(pr 1 gina NONE 400 0)" | jq -c '.data.repository.pullRequests.nodes[0].headRefOid = "newsha"' >/dev/null
jq -c '.data.repository.pullRequests.nodes[0].headRefOid = "newsha"' "${D}/page-first.json" >"${D}/p.json" && mv "${D}/p.json" "${D}/page-first.json"
run_bot
assert_eq "a new head commit that still breaks the limit is commented on again" 2 "$(commented)"

# ---------------------------------------------------------------------------
scenario "the close cap stops the run"
page "" "$(pr 1 h1 NONE 500 0)" "$(pr 2 h2 NONE 500 0)" "$(pr 3 h3 NONE 500 0)" >"${D}/page-first.json"
run_bot --max-closes 2
assert_eq "exit status" 0 "${rc}"
assert_eq "two were closed" 2 "$(closed)"
assert_eq "run.done says why it stopped" 1 "$(events "${D}/out.log" '.event == "run.done" and .stop_reason == "run_limit"')"

# ---------------------------------------------------------------------------
scenario "a permanent close failure fails the run"
page "" "$(pr 1 ian NONE 500 0)" "$(pr 2 jo NONE 500 0)" "$(pr 3 kim NONE 500 0)" >"${D}/page-first.json"
printf 'HTTP 403: Resource not accessible by integration\n' >"${D}/fail-close"
run_bot
assert_eq "exit status 1" 1 "${rc}"
assert_eq "each failure was logged" 2 "$(events "${D}/out.log" '.event == "pr.close_failed" and .failure_class == "permanent"')"
assert_eq "the run stopped after two permanent failures" 2 "$(calls "${D}/calls.log" close)"
assert_eq "and said so" 1 "$(events "${D}/out.log" '.event == "run.halted"')"

# ---------------------------------------------------------------------------
scenario "a transient close failure is not an error"
page "" "$(pr 1 lee NONE 500 0)" >"${D}/page-first.json"
printf 'HTTP 502: Bad Gateway\n' >"${D}/fail-close"
run_bot
assert_eq "exit status" 0 "${rc}"
assert_eq "classified transient" 1 "$(events "${D}/out.log" '.event == "pr.close_failed" and .failure_class == "transient"')"

# ---------------------------------------------------------------------------
scenario "a list failure fails the run and closes nothing"
printf 'HTTP 404: Not Found\n' >"${D}/fail-list"
run_bot
assert_eq "exit status 1" 1 "${rc}"
assert_eq "repo.list_failed was logged" 1 "$(events "${D}/out.log" '.event == "repo.list_failed"')"
assert_eq "nothing was closed" 0 "$(closed)"

# ---------------------------------------------------------------------------
scenario "the limits come from the environment"
page "" "$(pr 1 max NONE 150 0)" >"${D}/page-first.json"
RUN_ENV=(MAX_CHANGED_LINES=200)
run_bot
assert_eq "a raised size limit leaves the PR alone" 0 "$(closed)"
RUN_ENV=(MAX_CHANGED_LINES=lots)
run_bot
assert_eq "a bad value is refused" 2 "${rc}"
assert_eq "naming the setting" 1 "$(events "${D}/out.log" '.event == "run.fatal" and .setting == "MAX_CHANGED_LINES"')"
RUN_ENV=()

# ---------------------------------------------------------------------------
scenario "startup checks come from the shared runtime"
rc=0
env -i PATH="${TOOL_PATH}" HOME="${D}" REPO=XRPLF/xrpld GH_TIMEOUT=0 \
    "${BASH}" "${BOT}" >"${D}/out.log" 2>&1 || rc=$?
assert_eq "no repository or credentials is exit 2" 2 "${rc}"
rc=0
env -i PATH="${BIN}:${TOOL_PATH}" HOME="${D}" GH_TOKEN= \
    "${BASH}" "${BOT}" >"${D}/out.log" 2>&1 || rc=$?
assert_eq "no repository is exit 2" 2 "${rc}"
head -1 "${D}/out.log" >"${D}/first.log"
assert_eq "with run.fatal no_repos" 1 "$(events "${D}/first.log" '.event == "run.fatal" and .reason == "no_repos"')"
version_out="$("${BASH}" "${BOT}" --version)"
assert_contains "--version prints a version" "new-contributor-policy.sh" "${version_out}"

summary
