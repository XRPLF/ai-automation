# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154 # Globals are shared with config.sh and the sourcing bot.
#
# gh.sh - GitHub access: gh with a timeout, retried reads, failure classification, access diagnosis.
#
# Sourced, never executed. Shared by every polling bot in this repository.

# ---------------------------------------------------------------------------
# GitHub helpers
# ---------------------------------------------------------------------------
# A read runs inside $( ), so a variable it sets is lost on return. The error text
# goes to a file instead, which survives either way and is rewritten on every call,
# so last_error always reports the freshest failure rather than a stale one.
ERR_FILE=""

set_last_error() {
    [[ -n "${ERR_FILE}" ]] && printf '%s' "$1" >"${ERR_FILE}"
    return 0
}

last_error() {
    [[ -n "${ERR_FILE}" && -s "${ERR_FILE}" ]] && cat "${ERR_FILE}"
    return 0
}

# Will a later run plausibly get a different answer?
#
#   transient  a blip: the remedy is to try again, so nothing about the PR is
#              touched and the run still exits 0.
#   permanent  a settled no: reported on the PR with its error code, and the
#              run exits 1 so somebody looks at it.
#
# GitHub reports its secondary rate limit as a 403, so the transient markers
# are tested first and a 4xx does not veto them. Anything unrecognized is
# permanent: surfacing an unknown error once, loudly, beats retrying it
# silently on every tick with nobody any the wiser.
classify_failure() { # <raw-error>
    if grep -qiE 'HTTP 5[0-9]{2}|HTTP 429|HTTP 408|rate limit|abuse detection|submitted too quickly|time[d]? ?out|deadline exceeded|connection (reset|refused|closed)|broken pipe|unexpected EOF|\bEOF\b|TLS handshake|tls: |temporary failure in name resolution|no such host|server misbehaving|network is (unreachable|down)|i/o timeout|service unavailable|bad gateway|gateway time' <<<"$1"; then
        printf 'transient'
    else
        printf 'permanent'
    fi
}

# Whether to retry a *read* inside this run, which is a different question from
# classify_failure. A read is idempotent, so retrying an unrecognized error
# costs nothing and often works; only a settled refusal is worth giving up on
# immediately, because it will not fix itself in the next nine seconds.
#
# A GraphQL error carries no HTTP status, so the status rules alone would retry
# every NOT_FOUND three times. The `type` from the errors array settles those.
is_retryable() { # <raw-error>
    if grep -qE 'HTTP 429|rate limit|secondary' <<<"$1"; then
        return 0
    fi
    if grep -qE '"type" *: *"(NOT_FOUND|FORBIDDEN|UNAUTHORIZED|INSUFFICIENT_SCOPES|SAML_ENFORCED)"' <<<"$1"; then
        return 1
    fi
    if grep -qE 'HTTP 4[0-9]{2}' <<<"$1"; then
        return 1
    fi
    return 0
}

# gh has no request timeout of its own, so every call goes through timeout(1). A
# connected socket that stops sending bytes would otherwise stall the run until
# the platform kills it, which costs the lock as well as the cycle. Set by
# detect_gh_timeout; empty means unwrapped, which needs bash 4.4 to expand.
GH_TIMEOUT_PREFIX=()

# gh's stdout on success, a one-line summary on failure. The streams are kept
# apart, as handle_pr does for jq and the entrypoint for git: stderr goes to a file
# and is read only once the call has failed. Merged, anything gh writes to stderr
# while still exiting 0 - GH_DEBUG=api, say - becomes part of the payload callers
# parse as JSON.
#
# The failure text is gh's message plus the GraphQL `errors` array, never the
# `data`: a GraphQL error arrives as a whole response body, which for Q_PR is up to
# a hundred comment bodies, and that would both bury the message and copy PR text
# into the log. Exit 124 is timeout(1), which leaves no message of its own.
gh_graphql() { # <query> [gh args...]
    local query="$1" out rc=0 err
    shift
    err="${TMPDIR_RUN:-${TMPDIR:-/tmp}}/gh-stderr"
    out="$("${GH_TIMEOUT_PREFIX[@]}" gh api graphql -f query="${query}" "$@" 2>"${err}")" || rc=$?
    if ((rc == 0)); then
        printf '%s' "${out}"
        return 0
    fi
    ((rc == 124)) && printf 'gh timed out after %ss. ' "${GH_TIMEOUT}"
    printf '%s' "$(tr '\n' ' ' <"${err}" 2>/dev/null || true)"
    # Appended, not substituted: gh's message is the human-readable half and the
    # errors array carries the machine-readable `type` that is_retryable needs.
    printf ' %s' "$(jq -c '.errors // empty' <<<"${out}" 2>/dev/null || true)"
    return "${rc}"
}

# Read-only query with a small retry, since a scheduled job should ride out a
# blip rather than skip a cycle.
gql() {
    local attempt=1 out rc
    while :; do
        rc=0
        out="$(gh_graphql "$@")" || rc=$?
        if ((rc == 0)); then
            printf '%s' "${out}"
            return 0
        fi
        # Through emit, not raw to stderr: a verbatim gh dump is multi-line and
        # often contains GitHub's own JSON, which breaks the one-event-per-line
        # contract every consumer of this log relies on.
        [[ "${verbose}" == true ]] &&
            emit DEBUG gh.error "gh reported an error" attempt#="${attempt}" \
                gh_exit#="${rc}" error="$(error_summary "${out}")"
        if ((attempt >= GH_MAX_ATTEMPTS)) || ! is_retryable "${out}"; then
            set_last_error "${out}"
            return 1
        fi
        ((GH_RETRY_BASE_SECONDS > 0)) && sleep $((attempt * GH_RETRY_BASE_SECONDS))
        attempt=$((attempt + 1))
    done
}

# Mutations are not retried: a partial success would double-post.
mutate() { # <caller-function> [caller args...]
    local caller="$1"
    shift
    local out rc=0
    out="$("${caller}" "$@")" || rc=$?
    # Spacing every mutation, on both outcomes, because GitHub's secondary limits
    # count attempts rather than successes.
    [[ "${SLEEP_BETWEEN_MUTATIONS}" != 0 ]] && sleep "${SLEEP_BETWEEN_MUTATIONS}"
    if ((rc == 0)); then
        set_last_error ""
        return 0
    fi
    set_last_error "${out}"
    return 1
}

gql_mutate() { mutate gh_graphql "$@"; }

# Squeeze a gh/GraphQL failure into one line, keeping any status code or
# error type so it can be reported back on the PR.
error_summary() {
    local raw="$1" code
    code="$(grep -oE 'HTTP [0-9]{3}|FORBIDDEN|UNAUTHORIZED|NOT_FOUND|INSUFFICIENT_SCOPES|SAML_ENFORCED|RATE_LIMITED|MAX_NODE_LIMIT_EXCEEDED' <<<"${raw}" | head -1 || true)"
    raw="$(tr '\n' ' ' <<<"${raw}" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
    raw="${raw:0:400}"
    # Only prefix when the text does not already open with the code, or the
    # summary reads "HTTP 403: HTTP 403: ...".
    if [[ -n "${code}" && "${raw}" != "${code}"* ]]; then
        printf '%s: %s' "${code}" "${raw}"
    else
        printf '%s' "${raw}"
    fi
}

# Overridable only so the anonymous probe below can be pointed at a stub. This is
# the one place the bot talks to GitHub without going through gh, so leaving it
# hardcoded would make any test that reaches it depend on the network.
GITHUB_API_ROOT="${GITHUB_API_ROOT:-https://api.github.com}"

# Called when a repository read fails, to turn a bare status code into
# something actionable. Two independent signals: the shape of the token (a
# fine-grained PAT is deny-by-default, which surprises people on public repos)
# and whether the repo reads fine with no credentials at all.
diagnose_access() { # <owner> <name> <raw-error>
    local owner="$1" name="$2" raw="$3" token="" fine_grained=false anon=""

    token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    [[ "${token}" == github_pat_* ]] && fine_grained=true

    if grep -qiE 'HTTP 401|bad credentials' <<<"${raw}"; then
        emit ERROR access.token_rejected \
            "the token was rejected outright: expired, revoked, or mistyped. Check it with: gh api user" \
            reason=bad_credentials remedy=replace_token
        return
    fi
    if grep -qiE 'saml|single.sign.on' <<<"${raw}"; then
        emit ERROR access.sso_required \
            "the token needs SSO authorization for the ${owner} organization; authorize it on the token's own settings page" \
            reason=saml_enforced org="${owner}" remedy=authorize_sso
        return
    fi
    grep -qiE 'HTTP 403|HTTP 404|not accessible|forbidden|could not resolve to a repository' \
        <<<"${raw}" || return 0

    emit ERROR access.denied \
        "the token authenticated but cannot read ${owner}/${name}; GitHub answers 404 rather than 403 for repositories a token cannot see, so either code means the same thing here" \
        reason=not_visible_to_token \
        token_type="$(if [[ "${fine_grained}" == true ]]; then printf 'fine_grained_pat'; else printf 'other'; fi)"

    if [[ "${fine_grained}" == true ]]; then
        emit ERROR access.fine_grained_pat \
            "a fine-grained PAT is deny-by-default and can only see repositories explicitly granted to it, public ones included; re-create it selecting 'Public Repositories (read-only)', or have it granted ${owner}/${name} (which needs the ${owner} org to permit fine-grained tokens and an owner to approve), or use a classic PAT with the 'repo' scope. Filing requests additionally needs Pull requests: Read and write plus the Triage role." \
            reason=fine_grained_deny_by_default org="${owner}" \
            remedy=grant_repo_or_public_read
        return
    fi

    # Not obviously a fine-grained PAT - fall back to comparing against what an
    # anonymous client sees. Inconclusive if unauthenticated calls are
    # themselves being rate limited (60/hour per IP).
    if command -v curl >/dev/null 2>&1; then
        anon="$(curl -sS -m 15 -o /dev/null -w '%{http_code}' \
            -H 'Accept: application/vnd.github+json' \
            "${GITHUB_API_ROOT}/repos/${owner}/${name}" 2>/dev/null || true)"
    fi
    case "${anon}" in
        200) emit ERROR access.anonymous_probe \
            "${owner}/${name} reads fine with no credentials at all, so this is the token's permissions, not the repo or the network" \
            anonymous_status#=200 conclusion=token_permissions ;;
        404) emit ERROR access.anonymous_probe \
            "${owner}/${name} is not readable anonymously either - check the spelling, or it is private and the token lacks access" \
            anonymous_status#=404 conclusion=repo_missing_or_private ;;
        # anonymous_status# with an empty value renders as JSON null, so the field
        # keeps one type across all three branches of this event and a metric on
        # it cannot hit a type conflict. `conclusion` carries the meaning.
        *) emit DEBUG access.anonymous_probe \
            "anonymous read probe was inconclusive" \
            anonymous_status#="" conclusion=inconclusive ;;
    esac
}
