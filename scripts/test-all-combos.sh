#!/bin/bash
# Runs scripts/smoke-test.sh across the full (Slurm version x base OS)
# matrix: for each .env.<combo> file, switch to it, rebuild from a clean
# volume state, bring the cluster up, run the smoke test, tear down, and
# move on to the next combo regardless of pass/fail. Prints a summary
# table at the end and exits non-zero if any combo failed.
#
# This is the full acceptance gate for this repo: a change isn't done
# until this passes clean for every combo it could plausibly affect.
set -uo pipefail
cd "$(dirname "$0")/.."

COMBOS=(rockylinux-24.05.4 rockylinux-23.02.6 ubuntu-24.05.4 ubuntu-23.02.6)

ORIG_ENV=""
if [ -f .env ]; then
    ORIG_ENV=$(mktemp)
    cp .env "$ORIG_ENV"
fi
restore_env() {
    if [ -n "$ORIG_ENV" ] && [ -f "$ORIG_ENV" ]; then
        cp "$ORIG_ENV" .env
        rm -f "$ORIG_ENV"
    fi
    docker compose down -v >/dev/null 2>&1 || true
}
trap restore_env EXIT

declare -A RESULTS
OVERALL=0

for combo in "${COMBOS[@]}"; do
    echo
    echo "########################################"
    echo "# Combo: $combo"
    echo "########################################"

    if [ ! -f ".env.$combo" ]; then
        echo "SKIP: .env.$combo not found"
        RESULTS[$combo]="SKIP (no .env.$combo)"
        OVERALL=1
        continue
    fi

    cp ".env.$combo" .env
    docker compose down -v >/dev/null 2>&1

    BUILD_LOG=$(mktemp)
    if ! docker compose build >"$BUILD_LOG" 2>&1; then
        echo "BUILD FAILED for $combo -- last 30 lines:"
        tail -30 "$BUILD_LOG"
        RESULTS[$combo]="BUILD FAILED"
        OVERALL=1
        rm -f "$BUILD_LOG"
        continue
    fi
    rm -f "$BUILD_LOG"

    UP_LOG=$(mktemp)
    if ! docker compose up -d >"$UP_LOG" 2>&1; then
        echo "UP FAILED for $combo -- last 30 lines:"
        tail -30 "$UP_LOG"
        RESULTS[$combo]="UP FAILED"
        OVERALL=1
        rm -f "$UP_LOG"
        docker compose down -v >/dev/null 2>&1
        continue
    fi
    rm -f "$UP_LOG"

    if scripts/smoke-test.sh; then
        RESULTS[$combo]="PASS"
    else
        RESULTS[$combo]="FAIL"
        OVERALL=1
    fi

    docker compose down -v >/dev/null 2>&1
done

echo
echo "========================================"
echo "Summary"
echo "========================================"
for combo in "${COMBOS[@]}"; do
    printf "  %-25s %s\n" "$combo" "${RESULTS[$combo]:-UNKNOWN}"
done

exit $OVERALL
