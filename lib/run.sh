# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154 # Globals are shared with config.sh and the sourcing bot.
#
# run.sh - the start of a run, and what happens when it ends badly.
#
# Sourced, never executed. bot_start does everything a polling bot does before its own
# work: resolve and check the repository, check the prerequisites and the credentials,
# install the exit and signal traps, take the lock, identify the account, and load the
# state. A bot reaches it with its options already parsed and its settings validated.
#
# A bot may define these hooks, and bot_start calls each one that exists:
#
#   bot_preflight      after the prerequisites are checked, for checks of its own.
#   bot_after_lock     after the lock is held, before the first GitHub call.
#   abort_attrs        prints key=value attributes for the run.aborted events, one per
#                      line. It is called when the event is emitted, so it can read
#                      counters that change during the run.

# <hook> [array-name]: call the hook if the bot defined it. With an array name, the
# hook's output lines are read into that array.
run_hook() {
    declare -F "$1" >/dev/null || return 0
    if [[ -n "${2:-}" ]]; then
        mapfile -t "$2" < <("$1")
    else
        "$1"
    fi
}

# Everything below is reached only through the traps, never called directly.
# shellcheck disable=SC2329
cleanup() {
    # The lock goes first, deliberately. A platform shutting this run down gives
    # the trap a few seconds, and the two jobs are not equally urgent: losing a
    # marker costs one wasted API call on the next run, whereas an unreleased
    # lock makes the next tick a no-op and is only cleared after
    # LOCK_TTL_MINUTES. So the contended resource is freed while there is still
    # time, and both calls are shortened to fit the window rather than the
    # ordinary per-call timeouts.
    GCS_HTTP_TIMEOUT="${CLEANUP_HTTP_TIMEOUT}"
    GCS_TOKEN_TIMEOUT="${CLEANUP_HTTP_TIMEOUT}"
    GCS_MAX_ATTEMPTS=1
    release_lock || true
    state_save || true
    rm -rf "${TMPDIR_RUN}"
}

# Without these, an aborted run is indistinguishable from one that never
# started: the log simply stops after the last PR, with no terminal event to
# alert on. Both re-raise through exit, so cleanup still runs.
# shellcheck disable=SC2329
on_signal() { # <name> <status>
    local -a attrs=()
    run_hook abort_attrs attrs
    emit ERROR run.aborted \
        "the run was terminated by ${1} before it finished; the remaining PRs are left to the next run" \
        reason=signal signal="${1}" \
        ${attrs[@]+"${attrs[@]}"} duration_seconds#="${SECONDS}"
    exit "$2"
}

# Exits 2 rather than letting the failing command's own status through: an
# unexpected internal error is a fatal, and 1 is documented to mean "a PR hit a
# permanent error", which alerting has to be able to tell apart.
# shellcheck disable=SC2329
on_error() { # <line>
    # `set -E` inherits this trap into every $( ) subshell, so a failure inside one
    # fires it there and then again in the parent when the assignment fails. Only the
    # process that owns the run reports; the subshell just exits.
    [[ "${BASHPID:-$$}" == "$$" ]] || exit 2
    local -a attrs=()
    run_hook abort_attrs attrs
    emit ERROR run.aborted \
        "the run stopped on an unexpected error and did not finish" \
        reason=unexpected_error line#="${1}" \
        ${attrs[@]+"${attrs[@]}"} duration_seconds#="${SECONDS}"
    exit 2
}

bot_start() {
    # The repository, resolved before anything else, because the state and lock paths are
    # derived from it: the command line, else ${REPO}.
    [[ -z "${repo}" ]] && repo="${REPO:-}"
    # The event first, then the help. Every other exit-2 path emits run.fatal, and a bare
    # help dump carries no severity, no event and no time, so the runbook's filters and the
    # ERROR-severity metric both miss the one line that reports the failure.
    [[ -z "${repo}" ]] && {
        emit ERROR run.fatal \
            "no repository given: use --repo owner/name, or set REPO" \
            reason=no_repos
        usage 2
    }
    # Shape-checked before the split, so "/xrpld" and "XRPLF/" - one slash each, and so
    # past a slash count - cannot reach GitHub as an empty owner or name. Fatal rather than
    # a per-repo skip: one process watches one repository, so there is nothing left to fall
    # back to and this is the same class of mistake as naming none at all.
    [[ "${repo}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || {
        emit ERROR run.fatal "invalid repository '${repo}', expected owner/name" \
            reason=bad_repo given="${repo}"
        exit 2
    }
    owner="${repo%%/*}"
    name="${repo##*/}"

    parse_state_dir "${owner}" "${name}"
    if [[ "${STATE_IS_GCS}" == true ]]; then
        require_binaries gh jq curl mktemp sed grep tr head tail cat cp mv rm dirname uname
    else
        require_binaries gh jq flock mktemp sed grep tr head tail cat cp mv rm dirname uname
    fi
    # Tool-specific checks that need the prerequisites above.
    run_hook bot_preflight
    detect_date_flavor
    detect_gh_timeout

    if [[ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]] && ! gh auth status >/dev/null 2>&1; then
        emit ERROR run.fatal \
            "no GitHub credentials: set GH_TOKEN/GITHUB_TOKEN or run 'gh auth login'" \
            reason=no_credentials
        exit 2
    fi

    TMPDIR_RUN="$(mktemp -d)"
    ERR_FILE="${TMPDIR_RUN}/last-error"

    trap cleanup EXIT
    trap 'on_signal SIGTERM 143' TERM
    trap 'on_signal SIGINT 130' INT
    trap 'on_error "${LINENO}"' ERR

    if [[ "${STATE_IS_GCS}" == true ]]; then
        gcs_auth_refresh || exit 2
    fi

    lock_rc=0
    acquire_lock || lock_rc=$?
    case "${lock_rc}" in
        0) ;;
        1) exit 0 ;; # held by a live run, and that is not an error
        *) exit 2 ;;
    esac

    run_hook bot_after_lock

    # Through gql(), so the first GitHub call of the run gets the same retry as every
    # other read. A 502 here is a blip, not a bad token, and reporting it as one sent
    # people to check a credential that was fine.
    if ! viewer="$(gql '{ viewer { login } }' --jq .data.viewer.login)"; then
        viewer_error="$(error_summary "$(last_error)")"
        emit ERROR run.fatal \
            "cannot identify the authenticated account: ${viewer_error}" \
            reason=viewer_unknown error="${viewer_error}" \
            failure_class="$(classify_failure "$(last_error)")"
        exit 2
    fi
    if [[ -z "${viewer}" ]]; then
        emit ERROR run.fatal \
            "the API answered but named no login for this token; check that it is not a fine-grained token with no account scope" \
            reason=viewer_unknown
        exit 2
    fi

    state_load
    warn_if_state_is_ephemeral
}
