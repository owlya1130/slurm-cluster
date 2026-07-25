#!/bin/bash
# ResumeProgram (see config/slurm.conf). slurmctld invokes this as SlurmUser
# with a Slurm hostlist expression (e.g. "dynamic[1-2]" or "dynamic1") of the
# powered-down nodes it wants brought up. Docker container names are made to
# match NodeName 1:1 (docker-compose.yml's dynamic1/dynamic2 services), so
# starting the container is all that's needed -- slurmd inside it (started
# with -b, see entrypoint.sh) does the rest, registering back to controller
# once munge/wait_for_tcp succeed.
set -u
LOG=/var/log/slurm/power-save.log

echo "$(date -Is) resume: $*" >>"$LOG"
for node in $(scontrol show hostnames "$1"); do
    docker start "$node" >>"$LOG" 2>&1
done
