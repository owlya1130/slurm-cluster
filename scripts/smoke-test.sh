#!/bin/bash
# Full functional acceptance test for whatever combo is currently up
# (whatever docker compose up -d is running, per the active .env).
# This is the gate: a new requirement isn't done until this script exits 0
# for every combo it's expected to affect (scripts/test-all-combos.sh runs
# it across the full matrix). Assumes the cluster is already brought up;
# this script only tests, it does not build/deploy.
set -uo pipefail
cd "$(dirname "$0")/.."

PASS=0
FAIL=0
FAILED_CHECKS=()

ok()  { PASS=$((PASS + 1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL + 1)); FAILED_CHECKS+=("$1"); echo "  FAIL $1: $2" >&2; }
section() { echo; echo "== $1 =="; }

COMBO="${BASE_OS_FAMILY:-$(grep -E '^BASE_OS_FAMILY=' .env 2>/dev/null | cut -d= -f2)}-${SLURM_VERSION:-$(grep -E '^SLURM_VERSION=' .env 2>/dev/null | cut -d= -f2)}"
echo "Testing combo: $COMBO"

# ---- wait for the cluster to be ready ----
section "Waiting for cluster readiness"
READY=0
for _ in $(seq 1 30); do
    if docker compose exec -T controller sinfo -h -o "%D %t" 2>/dev/null | tr -s ' ' | grep -q '^2 idle$'; then
        READY=1
        break
    fi
    sleep 2
done
if [ "$READY" -ne 1 ]; then
    bad "cluster-ready" "controller never reported 2 idle nodes within 60s"
    echo
    echo "Cannot continue without a ready cluster. Recent logs:"
    docker compose logs --tail=20 controller c1 c2 2>&1
    exit 1
fi
ok "cluster reports 2 idle nodes"

# ---- container status ----
section "Container status"
if docker compose ps -a | grep -q "Exited"; then
    bad "container-status" "one or more containers exited: $(docker compose ps -a | grep Exited)"
else
    ok "no exited containers"
fi
if docker compose ps mysql | grep -q "healthy"; then
    ok "mysql healthy"
else
    bad "mysql-health" "mysql not reporting healthy"
fi

# ---- CLI job round trip ----
section "CLI job round trip (sbatch/squeue/sacct)"
OUTFILE="/home/testuser/smoketest-$$.log"
SBATCH_OUT=$(docker compose exec -T login bash -c "sbatch --wrap='hostname' -o $OUTFILE" 2>&1)
JOBID=$(echo "$SBATCH_OUT" | grep -oE '[0-9]+$' || true)
if [ -z "$JOBID" ]; then
    bad "sbatch" "could not parse job id from: $SBATCH_OUT"
else
    ok "sbatch submitted job $JOBID"
    STATE=""
    for _ in $(seq 1 15); do
        STATE=$(docker compose exec -T controller sacct -j "$JOBID" -o State -n 2>/dev/null | head -1 | tr -d '[:space:]')
        [ "$STATE" = "COMPLETED" ] && break
        sleep 1
    done
    if [ "$STATE" = "COMPLETED" ]; then
        ok "sacct reports job $JOBID COMPLETED"
    else
        bad "sacct" "job $JOBID did not reach COMPLETED (last state: $STATE)"
    fi
    HOSTOUT=$(docker compose exec -T login cat "$OUTFILE" 2>&1 | tr -d '[:space:]')
    if echo "$HOSTOUT" | grep -qE '^c[12]$'; then
        ok "job output is a compute node hostname ($HOSTOUT)"
    else
        bad "job-output" "expected c1 or c2, got: $HOSTOUT"
    fi
    docker compose exec -T login rm -f "$OUTFILE" >/dev/null 2>&1 || true
fi

# ---- REST API round trip ----
section "REST API round trip"
TOKEN=$(docker compose exec -T controller runuser -u testuser -- scontrol token username=testuser 2>/dev/null | cut -d= -f2 | tr -d '\r\n')
if [ -z "$TOKEN" ]; then
    bad "jwt-token" "could not generate a JWT token for testuser"
else
    ok "generated JWT token"

    # Map the compiled Slurm version to its REST API version string.
    # NOT derived from /openapi/v3's path listing: that document is
    # unreliable here -- on 24.05.4 it only lists v0.0.39 paths even
    # though v0.0.40 is the real, correct, and also-serving version for
    # that release (confirmed by the "release" field in its own ping
    # response). Explicit mapping avoids silently testing the wrong path.
    SLURM_VER=$(docker compose exec -T controller sinfo -V 2>/dev/null | awk '{print $2}')
    case "$SLURM_VER" in
        24.05.*) REST_VER="v0.0.40" ;;
        23.02.*) REST_VER="v0.0.39" ;;
        *) REST_VER="" ;;
    esac

    if [ -z "$REST_VER" ]; then
        bad "rest-version-detect" "no known REST API version mapping for Slurm $SLURM_VER -- update the case statement in this script"
    else
        ok "detected REST API version $REST_VER"

        PING_STATE=$(docker compose exec -T controller bash -c "curl -s -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurm/$REST_VER/ping | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d[\"pings\"][0][\"pinged\"])'" 2>/dev/null)
        if [ "$PING_STATE" = "UP" ]; then
            ok "REST ping UP"
        else
            bad "rest-ping" "expected UP, got: $PING_STATE"
        fi

        NODE_COUNT=$(docker compose exec -T controller bash -c "curl -s -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurm/$REST_VER/nodes | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d[\"nodes\"]))'" 2>/dev/null)
        if [ "$NODE_COUNT" = "2" ]; then
            ok "REST nodes returns 2 nodes"
        else
            bad "rest-nodes" "expected 2, got: $NODE_COUNT"
        fi

        PART_COUNT=$(docker compose exec -T controller bash -c "curl -s -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurm/$REST_VER/partitions | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d[\"partitions\"]))'" 2>/dev/null)
        if [ "$PART_COUNT" -ge 1 ] 2>/dev/null; then
            ok "REST partitions returns data ($PART_COUNT partition(s))"
        else
            bad "rest-partitions" "expected >=1, got: $PART_COUNT"
        fi

        RJOBID=$(docker compose exec -T controller bash -c "curl -s -X POST -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' -H 'Content-Type: application/json' -d '{\"script\": \"#!/bin/bash\nsleep 30\", \"job\": {\"name\": \"smoketest\", \"tasks\": 1, \"current_working_directory\": \"/tmp\", \"environment\": {\"PATH\": \"/bin:/usr/bin\"}}}' http://slurmrestd:6820/slurm/$REST_VER/job/submit | python3 -c 'import json,sys; print(json.load(sys.stdin).get(\"job_id\",\"\"))'" 2>/dev/null)
        if [ -z "$RJOBID" ]; then
            bad "rest-submit" "no job_id returned"
        else
            ok "REST submitted job $RJOBID"

            QSTATE=$(docker compose exec -T controller bash -c "curl -s -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurm/$REST_VER/job/$RJOBID | python3 -c 'import json,sys; d=json.load(sys.stdin); print(1 if d[\"jobs\"] else 0)'" 2>/dev/null)
            if [ "$QSTATE" = "1" ]; then
                ok "REST job query returns job $RJOBID"
            else
                bad "rest-job-query" "job $RJOBID not found in query response"
            fi

            CANCEL_ERRS=$(docker compose exec -T controller bash -c "curl -s -X DELETE -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurm/$REST_VER/job/$RJOBID | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d.get(\"errors\",[])))'" 2>/dev/null)
            if [ "$CANCEL_ERRS" = "0" ]; then
                ok "REST cancel job $RJOBID succeeded"
            else
                bad "rest-cancel" "cancel reported errors for job $RJOBID"
            fi
        fi

        DB_OK=$(docker compose exec -T controller bash -c "curl -s -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurmdb/$REST_VER/jobs | python3 -c 'import json,sys; d=json.load(sys.stdin); print(1 if \"jobs\" in d else 0)'" 2>/dev/null)
        if [ "$DB_OK" = "1" ]; then
            ok "REST slurmdb jobs endpoint responds"
        else
            bad "rest-slurmdb-jobs" "unexpected response shape"
        fi
    fi
fi

# ---- summary ----
section "Summary ($COMBO)"
echo "  passed: $PASS"
echo "  failed: $FAIL"
if [ "$FAIL" -gt 0 ]; then
    echo "  failed checks: ${FAILED_CHECKS[*]}"
    exit 1
fi
echo "All checks passed."
exit 0
