# shellcheck shell=bash
#
# preamble.sh - the bash-version floor, and settings every bot needs before anything else.
#
# Sourced, never executed. Shared by every polling bot in this repository.

# gh writes its HTTP trace to stderr when this is set, and still exits 0. Every read
# here captures gh's output and parses it as JSON, so an inherited value would corrupt
# every query. Unset, not honored: the bot has its own --verbose.
unset GH_DEBUG

# Checked here, before anything else, and written out by hand rather than through
# emit(). 4.4 is the floor: earlier releases treat "${empty_array[@]}" as an unbound
# variable under `set -u`, which this script relies on throughout, and they have no
# associative arrays at all. macOS still ships 3.2 as /bin/bash, so this fires there
# unless a newer bash is first on PATH. Everything below this point may use bash 4.4
# syntax; this block may not, or the shell it is meant to catch dies on the check
# itself. It carries a time and goes to stdout like every other event, because the
# one-object-per-line contract has to hold on the very first line too.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] ||
    { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
    printf '{"time":"%s","severity":"ERROR","event":"run.fatal","reason":"bash_too_old","message":"bash 4.4 or newer is required; this is %s at %s. On macOS: brew install bash, then run the script with that bash."}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo -)" \
        "${BASH_VERSION:-unknown}" "${BASH:-unknown}"
    exit 2
fi
