#!/bin/bash
# Runs scripts/smoke-test.sh across the full (Slurm version x base OS)
# matrix: for each envs/<combo>.env file, switch to it, rebuild from a clean
# volume state, bring the cluster up, run the smoke test, tear down, and
# move on to the next combo regardless of pass/fail. Prints a summary
# table at the end and exits non-zero if any combo failed.
#
# The combo list is discovered from envs/*.env rather than hardcoded, so
# adding a new Slurm version/OS combo is just dropping a new envs/*.env file
# -- nothing in this script needs to change.
#
# smoke-test.sh now includes the elastic/cloud-bursting pool (dynamic[1-2])
# checks, so each combo takes a couple of minutes given SuspendTime=30s --
# a full run across all 4 combos takes noticeably longer than before.
#
# dynamic1/dynamic2 are NOT docker-compose.yml services -- slurm-resume.sh
# creates them fresh on every resume and slurm-suspend.sh destroys them again
# on every suspend (see those scripts), so plain `docker compose down -v`
# doesn't know about them. Every teardown here also explicitly removes their
# container and volume as a defensive fallback, in case a run was
# interrupted mid-cycle and left one behind to leak into the next combo.
#
# This is the full acceptance gate for this repo: a change isn't done
# until this passes clean for every combo it could plausibly affect.
set -uo pipefail
cd "$(dirname "$0")/.."

COMBOS=()
for f in envs/*.env; do
    [ -e "$f" ] || continue
    combo="$(basename "$f" .env)"
    COMBOS+=("$combo")
done
if [ "${#COMBOS[@]}" -eq 0 ]; then
    echo "No envs/*.env files found -- nothing to test." >&2
    exit 1
fi

teardown() {
    docker compose down -v >/dev/null 2>&1
    docker rm -f dynamic1 dynamic2 >/dev/null 2>&1 || true
    docker volume rm slurm-cluster_slurmd_dynamic1_var slurm-cluster_slurmd_dynamic2_var >/dev/null 2>&1 || true
}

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
    teardown
}
trap restore_env EXIT

declare -A RESULTS
OVERALL=0

for combo in "${COMBOS[@]}"; do
    echo
    echo "########################################"
    echo "# Combo: $combo"
    echo "########################################"

    cp "envs/$combo.env" .env
    teardown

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
        teardown
        continue
    fi
    rm -f "$UP_LOG"

    if scripts/smoke-test.sh; then
        RESULTS[$combo]="PASS"
    else
        RESULTS[$combo]="FAIL"
        OVERALL=1
    fi

    teardown
done

echo
echo "========================================"
echo "Summary"
echo "========================================"
for combo in "${COMBOS[@]}"; do
    printf "  %-25s %s\n" "$combo" "${RESULTS[$combo]:-UNKNOWN}"
done

exit $OVERALL
