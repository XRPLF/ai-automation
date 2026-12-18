# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154 # Globals are shared with config.sh and the sourcing bot.
#
# preflight.sh - prerequisite checks and portable date arithmetic.
#
# Sourced, never executed. Shared by every polling bot in this repository.

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
# Every external command the script runs is checked up front, coreutils included: a
# missing one discovered mid-run produces a raw non-JSON line and a fatal that names
# the wrong cause. `flock` matters most, because "command not found" is exit 127,
# which is indistinguishable from "the lock is held" unless it is checked, so a
# missing flock would turn every run into a silent no-op.

# Package suggestions, tailored to whatever this machine looks like.
install_hint() { # <binary>
    local os
    os="$(uname -s 2>/dev/null || echo unknown)"
    case "$1:${os}" in
        gh:Darwin) echo "brew install gh" ;;
        gh:*) echo "see https://github.com/cli/cli#installation" ;;
        jq:Darwin) echo "brew install jq" ;;
        jq:*) echo "apt-get install jq  (or dnf install jq)" ;;
        curl:Darwin) echo "brew install curl" ;;
        curl:*) echo "apt-get install curl  (or dnf install curl)" ;;
        flock:Darwin) echo "brew install flock" ;;
        flock:*) echo "apt-get install util-linux  (or dnf install util-linux)" ;;
        bash:Darwin) echo "brew install bash, then run the script with that bash" ;;
        bash:*) echo "apt-get install bash" ;;
        *) echo "install $1 and make sure it is on PATH" ;;
    esac
}

require_binaries() { # <binary>...
    local b missing=()
    for b in "$@"; do
        command -v "${b}" >/dev/null 2>&1 || missing+=("${b}")
    done
    if ((${#missing[@]} > 0)); then
        emit ERROR run.fatal "missing required program(s): ${missing[*]}" \
            reason=missing_prerequisites missing="${missing[*]}"
        for b in "${missing[@]}"; do
            emit ERROR run.prerequisite_missing "${b} - $(install_hint "${b}")" \
                program="${b}" hint="$(install_hint "${b}")"
        done
        exit 2
    fi
}

# timeout(1) is in coreutils, which the runtime image has. A machine without it
# still runs, just without the guard, so this warns rather than refusing.
detect_gh_timeout() {
    ((GH_TIMEOUT == 0)) && return 0
    local t
    for t in timeout gtimeout; do
        if command -v "${t}" >/dev/null 2>&1; then
            GH_TIMEOUT_PREFIX=("${t}" "${GH_TIMEOUT}")
            return 0
        fi
    done
    emit WARNING run.no_gh_timeout \
        "neither timeout nor gtimeout is on PATH, so gh calls are unbounded and a hung connection will stall this run until the platform kills it" \
        remedy=install_coreutils
    return 0
}

# GNU and BSD date disagree about relative dates, and this runs on Linux but
# gets tested on macOS. Probe once, then go through date_days_ago() and
# date_minutes_ago().
DATE_FLAVOR=""
detect_date_flavor() {
    if date -u -d "1 day ago" +%Y >/dev/null 2>&1; then
        DATE_FLAVOR=gnu
    elif date -u -v-1d +%Y >/dev/null 2>&1; then
        DATE_FLAVOR=bsd
    else
        emit ERROR run.fatal \
            "cannot compute relative dates with this 'date' implementation (neither 'date -d' nor 'date -v' works)" \
            reason=unusable_date
        exit 2
    fi
}

# RFC 3339, that many days or minutes before now. One function for both, because the
# two differed only in the unit word and the BSD suffix - and the suffixes are
# case-sensitive in a way that is easy to get wrong: -v-1d is a day, -v-1M is a minute
# and -v-1m is a month.
date_ago() { # <count> <days|minutes>
    local n="$1" unit="$2"
    case "${DATE_FLAVOR}:${unit}" in
        gnu:*) date -u -d "${n} ${unit} ago" +%Y-%m-%dT%H:%M:%SZ ;;
        bsd:days) date -u -v-"${n}"d +%Y-%m-%dT%H:%M:%SZ ;;
        bsd:minutes) date -u -v-"${n}"M +%Y-%m-%dT%H:%M:%SZ ;;
        *)
            emit ERROR run.fatal \
                "date_ago called with unit '${unit}' before detect_date_flavor" \
                reason=internal
            exit 2
            ;;
    esac
}

date_days_ago() { # <days>
    date_ago "$1" days
}

date_minutes_ago() { # <minutes>
    date_ago "$1" minutes
}
