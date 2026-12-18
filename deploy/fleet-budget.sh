#!/usr/bin/env bash
#
# fleet-budget.sh - check that every tool together fits GitHub's hourly GraphQL quota.
#
# The quota is per account, and every tool runs as the same account, so one tool's check
# cannot see what the others spend. This runs rate-budget.sh for each tool, which also
# validates that tool's jobs.json, and sums their totals.
#
# Usage: ./fleet-budget.sh [tool...]
#   With no arguments, every directory beside this one that has a deploy/tool.conf.
#
set -Eeuo pipefail

SUITE_DIR="$(cd "$(dirname "$0")" && pwd)"
QUOTA="${QUOTA:-5000}"

tools=("$@")
if ((${#tools[@]} == 0)); then
    for conf in "${SUITE_DIR}"/../*/deploy/tool.conf; do
        [[ -e "${conf}" ]] || continue
        tools+=("$(basename "$(dirname "$(dirname "${conf}")")")")
    done
fi
((${#tools[@]} > 0)) || {
    echo "no tool has a deploy/tool.conf" >&2
    exit 2
}

fleet=0
for tool in "${tools[@]}"; do
    printf '== %s ==\n' "${tool}"
    out="$("${SUITE_DIR}/rate-budget.sh" "${tool}")" || {
        printf '%s\n' "${out}"
        exit 1
    }
    printf '%s\n' "${out}"
    fleet=$((fleet + $(awk -F'\t' '$1 == "budget" && $2 == "TOTAL" {print $5}' <<<"${out}")))
done

printf '\nall tools: %s of %s points/hour per account (%s%%)\n' \
    "${fleet}" "${QUOTA}" "$((fleet * 100 / QUOTA))"
if ((fleet >= QUOTA)); then
    echo "REFUSING: the tools together exceed the ${QUOTA}/hour GraphQL quota." >&2
    exit 1
fi
