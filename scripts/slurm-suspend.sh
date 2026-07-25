#!/bin/bash
# SuspendProgram (see config/slurm.conf). slurmctld invokes this as SlurmUser
# with a Slurm hostlist expression of the nodes that have been idle for
# SuspendTime seconds. See slurm-resume.sh for the name-matching contract.
set -u
LOG=/var/log/slurm/power-save.log

echo "$(date -Is) suspend: $*" >>"$LOG"
for node in $(scontrol show hostnames "$1"); do
    docker stop "$node" >>"$LOG" 2>&1
done
