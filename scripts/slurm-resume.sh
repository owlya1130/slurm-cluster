#!/bin/bash
# ResumeProgram (see config/slurm.conf). slurmctld invokes this as SlurmUser
# with a Slurm hostlist expression (e.g. "dynamic[1-2]" or "dynamic1") of the
# powered-down nodes it wants brought up.
#
# Every resume builds a brand new container -- not just `docker start` on a
# pre-existing one -- to mirror real cloud-bursting semantics: a "resume" is
# a fresh instance, not the same machine waking back up. slurm-suspend.sh is
# the other half of this contract: it destroys the container and its local
# slurmd_<node>_var volume on the way down, so there's never a stale one for
# this script to accidentally reuse.
#
# Docker container names are made to match NodeName 1:1 (same convention
# entrypoint.sh and slurm-suspend.sh use), and use the `name: slurm-cluster`
# pinned project name from docker-compose.yml for the network/volume names.
# slurmd inside the new container (started with -b, see entrypoint.sh) does
# the rest, registering back to controller once munge/wait_for_tcp succeed.
set -u
LOG=/var/log/slurm/power-save.log
SLURM_IMAGE=$(cat /etc/slurm-image 2>/dev/null)
# See entrypoint.sh's slurmctld case: dynamic[1-2] are LDAP clients too
# (setup_ldap_client), and this is the only way to hand that credential to a
# `docker create`d container -- Slurm invokes this script with its own
# constructed environment, not slurmctld's.
LDAP_ADMIN_PASSWORD=$(cat /etc/slurm-ldap-admin-password 2>/dev/null)

echo "$(date -Is) resume: $*" >>"$LOG"
for node in $(scontrol show hostnames "$1"); do
    docker create \
        --name "$node" \
        --hostname "$node" \
        --network slurm-cluster_slurm-net \
        --network-alias "$node" \
        -v "slurm-cluster_slurmd_${node}_var:/var/spool/slurmd" \
        -v "slurm-cluster_slurm_home:/home" \
        -e "LDAP_ADMIN_PASSWORD=${LDAP_ADMIN_PASSWORD}" \
        "$SLURM_IMAGE" \
        slurmd >>"$LOG" 2>&1
    docker start "$node" >>"$LOG" 2>&1
done
