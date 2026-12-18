# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154 # Globals are shared with config.sh and the sourcing bot.
#
# validate.sh - option and setting validation: need_value and the require_* checks.
#
# Sourced, never executed. Shared by every polling bot in this repository.

# Every option that takes a value checks for it first. Reading "$2" under `set -u`
# without checking dies with a raw bash "unbound variable" and exit 1, which
# collides with the documented meaning of exit 1 (a PR hit a permanent error), so
# alerting could not tell a typo from a real failure.
need_value() { # <option> <remaining-arg-count>
    (($2 >= 2)) || {
        emit ERROR run.fatal "option $1 needs a value" \
            reason=bad_option setting="$1" given=""
        exit 2
    }
}

# Refuses an unknown format, and logs the refusal as JSON, which every consumer parses.
# Called after the options are read, so --log-format is honored.
validate_log_format() {
    case "${LOG_FORMAT}" in
        json | text) ;;
        *)
            bad_format="${LOG_FORMAT}"
            LOG_FORMAT=json
            emit ERROR run.fatal \
                "unknown log format '${bad_format}'; expected json or text" \
                reason=bad_log_format given="${bad_format}"
            exit 2
            ;;
    esac
}

# Settings that reach the log as raw JSON, or arithmetic, have to be validated
# before either happens: an unchecked value would produce a malformed log line
# instead of a clear complaint.
# One shape for all four, so the event, the reason code and the attributes cannot
# drift between them. The wrappers stay, because the call sites below read better
# naming the kind of value than the pattern that matches it.
require_match() { # <name> <value> <regex> <what-it-must-be>
    [[ "$2" =~ $3 ]] && return 0
    emit ERROR run.fatal "${1} must be ${4}, not '${2}'" \
        reason=bad_option setting="${1}" given="${2}"
    exit 2
}

require_integer() { # <name> <value>
    require_match "$1" "$2" '^[0-9]+$' "a non-negative integer"
}

require_number() { # <name> <value>
    require_match "$1" "$2" '^[0-9]+([.][0-9]+)?$' "a non-negative number"
}

require_boolean() { # <name> <value>
    require_match "$1" "$2" '^(true|false)$' "true or false"
}

# A GitHub login is letters, digits and hyphens. The handle is interpolated into a
# jq regex, so anything else either silently matches nothing (a leading '@' turns
# the pattern into '@@name') or aborts the run outright (an unbalanced paren is a
# jq regex error). Restricting it to a legal login makes both impossible and
# removes the need to escape it downstream.
require_handle() { # <name> <value>
    require_match "$1" "$2" '^[A-Za-z0-9][A-Za-z0-9-]*$' \
        "a GitHub login with no leading '@' (letters, digits and hyphens only)"
}

# Checks the settings in config.sh. Called after the options are read.
validate_common_config() {
    validate_log_format
    require_integer MARKER_MAX_AGE_DAYS "${MARKER_MAX_AGE_DAYS}"
    require_integer LOCK_TTL_MINUTES "${LOCK_TTL_MINUTES}"
    require_integer PROGRESS_EVERY "${PROGRESS_EVERY}"
    [[ -n "${EXPECTED_OPEN_PRS}" ]] && require_integer EXPECTED_OPEN_PRS "${EXPECTED_OPEN_PRS}"
    require_integer MAX_CONSECUTIVE_TRANSIENT "${MAX_CONSECUTIVE_TRANSIENT}"
    require_integer MAX_CONSECUTIVE_PERMANENT "${MAX_CONSECUTIVE_PERMANENT}"
    require_integer MAX_CONSECUTIVE_READ_FAILURES "${MAX_CONSECUTIVE_READ_FAILURES}"
    require_integer RUN_DEADLINE_SECONDS "${RUN_DEADLINE_SECONDS}"
    require_integer GH_TIMEOUT "${GH_TIMEOUT}"
    require_integer GCS_HTTP_TIMEOUT "${GCS_HTTP_TIMEOUT}"
    require_integer GCS_TOKEN_TIMEOUT "${GCS_TOKEN_TIMEOUT}"
    require_integer CLEANUP_HTTP_TIMEOUT "${CLEANUP_HTTP_TIMEOUT}"
    require_integer GCS_MAX_ATTEMPTS "${GCS_MAX_ATTEMPTS}"
    require_integer GCS_RETRY_BASE_SECONDS "${GCS_RETRY_BASE_SECONDS}"
    require_integer GH_RETRY_BASE_SECONDS "${GH_RETRY_BASE_SECONDS}"
    require_integer GH_MAX_ATTEMPTS "${GH_MAX_ATTEMPTS}"
    require_number SLEEP_BETWEEN_MUTATIONS "${SLEEP_BETWEEN_MUTATIONS}"
    require_boolean TRANSIENT_FAILURES_ARE_ERRORS "${TRANSIENT_FAILURES_ARE_ERRORS}"
}
