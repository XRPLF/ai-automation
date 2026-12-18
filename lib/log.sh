# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154 # Globals are shared with config.sh and the sourcing bot.
#
# log.sh - one-event-per-line logging: emit, die and usage.
#
# Sourced, never executed. Shared by every polling bot in this repository.

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
#   emit <severity> <event> <message> [key=value | key#=rawjson]...
#
# One event per line: a JSON object in json mode, logfmt in text mode. Cloud
# Logging promotes `severity`, `message` and `time` onto the entry and puts the
# rest in jsonPayload; `event`, `repo` and `pr` are also copied into
# logging.googleapis.com/labels so they can be filtered as labels.
#
# A trailing '#' on a key emits the value as raw JSON, so numbers and booleans
# stay typed and Cloud Logging can build metrics on them. Every setting that
# reaches the log that way is validated at startup. `repo` and `pr` come from the
# current context, so call sites do not repeat them. One stream, so events stay in
# order and severity rather than the choice of stream marks a problem.

# Fixed for the whole process so timestamps are UTC and the control-character
# scrub below collates predictably.
export TZ=UTC
export LC_ALL=C

ctx_repo=""
ctx_pr=""

# The log stream, held open separately from stdout. Reads are captured with $( ), so
# an event written to stdout inside one would land in the payload instead of the log,
# and the decision would then be computed from a null document. Writing to this fd
# means an event reaches the log from anywhere, including inside a substitution.
exec {LOG_FD}>&1

log_time() {
    # bash 5 can format this without forking; older shells fall back to date,
    # and preflight tolerates date being missing altogether.
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        local now="${EPOCHREALTIME}" secs frac
        secs="${now%%[.,]*}"
        frac="${now#*[.,]}"
        printf '%(%Y-%m-%dT%H:%M:%S)T.%sZ' "${secs}" "${frac:0:3}"
    else
        date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf -- '-'
    fi
}

# RFC 3339, second resolution. Used for stored timestamps, which are compared
# as strings, so the format has to be stable.
timestamp_now() { date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf -- '-'; }

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    s="${s//[$'\x01'-$'\x1f']/ }"
    printf '%s' "${s}"
}

emit() { # <severity> <event> <message> [key=value | key#=rawjson]...
    local severity="$1" event="$2" message="$3"
    shift 3
    [[ "${severity}" == DEBUG && "${verbose}" != true ]] && return 0

    local -a pairs=()
    [[ -n "${ctx_repo}" ]] && pairs+=("repo=${ctx_repo}")
    [[ -n "${ctx_pr}" ]] && pairs+=("pr#=${ctx_pr}")
    pairs+=("$@")

    local kv key val out
    if [[ "${LOG_FORMAT}" == text ]]; then
        out="$(log_time) ${severity} ${event}"
        [[ -n "${message}" ]] && out+=" ${message}"
        for kv in "${pairs[@]}"; do
            key="${kv%%=*}"
            val="${kv#*=}"
            # Newlines and tabs would split one event across lines, and a value
            # containing a space or '=' is unparseable as logfmt unless quoted.
            val="${val//$'\n'/ }"
            val="${val//$'\r'/ }"
            val="${val//$'\t'/ }"
            if [[ "${val}" == *[[:space:]=]* || -z "${val}" ]]; then
                val="\"${val//\"/\\\"}\""
            fi
            out+=" ${key%\#}=${val}"
        done
        printf '%s\n' "${out}" >&"${LOG_FD}"
        return 0
    fi

    out="{\"time\":\"$(log_time)\",\"severity\":\"${severity}\""
    out+=",\"event\":\"$(json_escape "${event}")\""
    [[ -n "${message}" ]] && out+=",\"message\":\"$(json_escape "${message}")\""
    for kv in "${pairs[@]}"; do
        key="${kv%%=*}"
        val="${kv#*=}"
        if [[ "${key}" == *\# ]]; then
            [[ -z "${val}" ]] && val=null
            out+=",\"$(json_escape "${key%\#}")\":${val}"
        else
            out+=",\"$(json_escape "${key}")\":\"$(json_escape "${val}")\""
        fi
    done
    # Labels are indexed, so the three things worth filtering on go there too.
    out+=",\"logging.googleapis.com/labels\":{\"event\":\"$(json_escape "${event}")\""
    [[ -n "${ctx_repo}" ]] && out+=",\"repo\":\"$(json_escape "${ctx_repo}")\""
    [[ -n "${ctx_pr}" ]] && out+=",\"pr\":\"$(json_escape "${ctx_pr}")\""
    out+='}'
    printf '%s}\n' "${out}" >&"${LOG_FD}"
}

# A usage error, before there is anything more specific to name. Carries a
# `reason` like every other run.fatal, so a filter on that field misses nothing.
die() {
    emit ERROR run.fatal "$*" reason=bad_option
    exit 2
}
usage() {
    # The range ends on an explicit sentinel, because a sed range stops *on* its
    # matching line and would otherwise drop the last paragraph. -E, because BSD sed
    # has no \? in a basic regular expression.
    sed -n '/^# Usage/,/^# --- end usage ---/p' "$0" |
        sed -E '/^# --- end usage ---$/d; /^# ?-+$/d; s/^# ?//'
    exit "${1:-2}"
}
