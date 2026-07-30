#!/bin/bash
# Full functional acceptance test for whatever combo is currently up
# (whatever docker compose up -d is running, per the active .env).
# This is the gate: a new requirement isn't done until this script exits 0
# for every combo it's expected to affect (scripts/test-all-combos.sh runs
# it across the full matrix). Assumes the cluster is already brought up;
# this script only tests, it does not build/deploy.
#
# Includes the elastic/cloud-bursting pool (dynamic[1-2]) acceptance checks,
# so a full run takes a couple of minutes given SuspendTime=30s -- there is
# no separate fast-only variant.
set -uo pipefail
cd "$(dirname "$0")/.."

PASS=0
FAIL=0
FAILED_CHECKS=()

ok()  { PASS=$((PASS + 1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL + 1)); FAILED_CHECKS+=("$1"); echo "  FAIL $1: $2" >&2; }
section() { echo; echo "== $1 =="; }

node_running() {
    docker ps --filter "name=^${1}$" --format '{{.Names}}' | grep -q "^${1}\$"
}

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
    docker compose logs --tail=20 controller persistent1 persistent2 2>&1
    exit 1
fi
ok "cluster reports 2 idle nodes"

# ---- container status ----
section "Container status"
# dynamic1/dynamic2 are the elastic pool (see CLAUDE.md) -- SuspendProgram
# destroys them outright when idle (not just stops them), but exclude them
# here too in case a check runs mid-cycle and catches one briefly Exited
# before removal; any *other* exited container is a real failure.
EXITED=$(docker compose ps -a | grep Exited | grep -vE '^dynamic[12] ')
if [ -n "$EXITED" ]; then
    bad "container-status" "one or more containers exited: $EXITED"
else
    ok "no unexpectedly exited containers"
fi
if docker compose ps mysql | grep -q "healthy"; then
    ok "mysql healthy"
else
    bad "mysql-health" "mysql not reporting healthy"
fi
if docker compose ps ldap | grep -q "healthy"; then
    ok "ldap healthy"
else
    bad "ldap-health" "ldap not reporting healthy"
fi

# ---- LDAP client (NSS) ----
# No seeded users/groups to check by name (see CLAUDE.md -- users/groups are
# created manually, not auto-seeded), so this only checks the structural,
# always-true parts: nslcd is running on every role container and an admin
# bind against the base DN works at all. (Not anonymous: the ldap server's
# default ACL is `to * by self read by dn="cn=admin,..." write by * none`,
# so anonymous has no read access to ordinary entries -- see CLAUDE.md.)
section "LDAP client (nslcd)"
LDAP_ADMIN_PW="${LDAP_ADMIN_PASSWORD:-$(grep -E '^LDAP_ADMIN_PASSWORD=' .env 2>/dev/null | cut -d= -f2)}"
LDAP_SEARCH_OK=$(docker compose exec -T controller ldapsearch -x -H ldap://ldap:389 -D "cn=admin,dc=cluster,dc=local" -w "$LDAP_ADMIN_PW" -b dc=cluster,dc=local -s base 2>/dev/null | grep -c '^dn:')
if [ "$LDAP_SEARCH_OK" = "1" ]; then
    ok "admin ldapsearch against base DN succeeds"
else
    bad "ldap-admin-search" "expected 1 base-DN result, got: $LDAP_SEARCH_OK"
fi
NSLCD_MISSING=()
for role in controller persistent1 persistent2 login slurmrestd slurmdbd; do
    if docker compose exec -T "$role" pgrep nslcd >/dev/null 2>&1; then
        :
    else
        NSLCD_MISSING+=("$role")
    fi
done
if [ "${#NSLCD_MISSING[@]}" -eq 0 ]; then
    ok "nslcd running on every role container"
else
    bad "nslcd-running" "nslcd not running on: ${NSLCD_MISSING[*]}"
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
    if echo "$HOSTOUT" | grep -qE '^persistent[12]$'; then
        ok "job output is a compute node hostname ($HOSTOUT)"
    else
        bad "job-output" "expected persistent1 or persistent2, got: $HOSTOUT"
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

        # 4, not 2: persistent[1-2] (persistent partition) plus dynamic[1-2]
        # (dynamic partition, State=CLOUD -- still a node record even while
        # powered down). See CLAUDE.md's "Elastic/cloud-bursting pool" section.
        NODE_COUNT=$(docker compose exec -T controller bash -c "curl -s -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurm/$REST_VER/nodes | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d[\"nodes\"]))'" 2>/dev/null)
        if [ "$NODE_COUNT" = "4" ]; then
            ok "REST nodes returns 4 nodes"
        else
            bad "rest-nodes" "expected 4, got: $NODE_COUNT"
        fi

        PART_COUNT=$(docker compose exec -T controller bash -c "curl -s -H 'X-SLURM-USER-NAME: testuser' -H 'X-SLURM-USER-TOKEN: $TOKEN' http://slurmrestd:6820/slurm/$REST_VER/partitions | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d[\"partitions\"]))'" 2>/dev/null)
        if [ "$PART_COUNT" -eq 2 ] 2>/dev/null; then
            ok "REST partitions returns 2 partitions (persistent, dynamic)"
        else
            bad "rest-partitions" "expected 2, got: $PART_COUNT"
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

# ---- elastic/cloud-bursting pool (dynamic partition) ----
# dynamic1/dynamic2 are never pre-created: scripts/slurm-resume.sh builds
# each one from scratch on every resume and scripts/slurm-suspend.sh
# destroys it (container + its local volume) on every suspend, so between
# cycles neither container should exist at all -- not just be stopped. See
# those scripts' comments for why (mirrors real cloud-bursting instances).
section "Baseline: dynamic nodes powered down, no leftover container"
BASE_STATE=$(docker compose exec -T controller sinfo -N -h -o "%N %t" 2>/dev/null | grep -E '^dynamic[12] ')
echo "  $BASE_STATE"
if echo "$BASE_STATE" | grep -q '~'; then
    ok "dynamic1/dynamic2 report powered-down state (~) in Slurm"
else
    bad "baseline-state" "expected dynamic[1-2] state to carry a '~' (powered down) suffix, got: $BASE_STATE"
fi
if docker inspect dynamic1 >/dev/null 2>&1 || docker inspect dynamic2 >/dev/null 2>&1; then
    bad "baseline-containers" "dynamic1/dynamic2 container(s) already exist before the test started -- a previous suspend may not have fully destroyed them"
else
    ok "no leftover dynamic1/dynamic2 container"
fi

section "Saturate persistent[1-2] to force a resume, plus a dynamic-only job"
JOBIDS=()
for _ in 1 2 3; do
    OUT=$(docker compose exec -T login bash -c "sbatch --partition=persistent,dynamic --wrap='sleep 45' --cpus-per-task=2 -o /dev/null" 2>&1)
    JID=$(echo "$OUT" | grep -oE '[0-9]+$' || true)
    [ -n "$JID" ] && JOBIDS+=("$JID")
done
if [ "${#JOBIDS[@]}" -eq 3 ]; then
    ok "submitted 3 overflow jobs (${JOBIDS[*]}), requesting 6 CPUs against persistent[1-2]'s 4"
else
    bad "submit-load" "expected 3 overflow job ids, got: ${JOBIDS[*]:-none}"
fi

# Also cover a job pinned to *only* the dynamic partition (no persistent
# fallback) -- distinct code path from the overflow case above, since a job
# that never lists persistent must still be schedulable once the node powers
# on, not just able to piggyback on an already-saturated partition.
DYNOUT=$(docker compose exec -T login bash -c "sbatch --partition=dynamic --wrap='hostname' -o /dev/null" 2>&1)
DYNJID=$(echo "$DYNOUT" | grep -oE '[0-9]+$' || true)
if [ -n "$DYNJID" ]; then
    ok "submitted dynamic-only job $DYNJID (--partition=dynamic, no persistent fallback)"
else
    bad "submit-dynamic-only" "expected a job id, got: $DYNOUT"
fi

section "Wait for dynamic1/dynamic2 to power on (ResumeProgram)"
RESUMED=0
for _ in $(seq 1 40); do
    if node_running dynamic1 || node_running dynamic2; then
        RESUMED=1
        break
    fi
    sleep 3
done
if [ "$RESUMED" -eq 1 ]; then
    ok "at least one dynamic node container is running (ResumeProgram fired)"
else
    bad "resume" "no dynamic node container started within ~120s"
    docker compose exec -T controller cat /var/log/slurm/power-save.log 2>&1 | tail -20
fi

section "Wait for queued jobs to complete"
ALL_JOBIDS=("${JOBIDS[@]}")
[ -n "$DYNJID" ] && ALL_JOBIDS+=("$DYNJID")
ALL_DONE=1
for jid in "${ALL_JOBIDS[@]}"; do
    STATE=""
    for _ in $(seq 1 40); do
        STATE=$(docker compose exec -T controller sacct -j "$jid" -o State -n 2>/dev/null | head -1 | tr -d '[:space:]')
        [ "$STATE" = "COMPLETED" ] && break
        sleep 3
    done
    if [ "$STATE" != "COMPLETED" ]; then
        ALL_DONE=0
        echo "  job $jid ended in state: $STATE" >&2
    fi
done
if [ "$ALL_DONE" -eq 1 ]; then
    ok "all jobs (overflow + dynamic-only) reached COMPLETED"
else
    bad "job-completion" "one or more jobs did not complete"
fi

if [ -n "$DYNJID" ]; then
    DYNNODE=$(docker compose exec -T controller sacct -j "$DYNJID" -o NodeList -n 2>/dev/null | head -1 | tr -d '[:space:]')
    if echo "$DYNNODE" | grep -qE '^dynamic[12]$'; then
        ok "dynamic-only job $DYNJID ran on $DYNNODE"
    else
        bad "dynamic-only-node" "expected dynamic1 or dynamic2, got: $DYNNODE"
    fi
fi

section "Wait for dynamic1/dynamic2 to be destroyed (SuspendProgram, SuspendTime=30s)"
SUSPENDED=0
for _ in $(seq 1 40); do
    if ! docker inspect dynamic1 >/dev/null 2>&1 && ! docker inspect dynamic2 >/dev/null 2>&1; then
        SUSPENDED=1
        break
    fi
    sleep 3
done
if [ "$SUSPENDED" -eq 1 ]; then
    ok "dynamic1/dynamic2 containers fully destroyed again (SuspendProgram fired)"
else
    bad "suspend" "dynamic node container(s) still exist ~120s after jobs completed"
    docker compose exec -T controller cat /var/log/slurm/power-save.log 2>&1 | tail -20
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
