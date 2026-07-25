#!/bin/bash
# SuspendProgram (see config/slurm.conf). slurmctld invokes this as SlurmUser
# with a Slurm hostlist expression of the nodes that have been idle for
# SuspendTime seconds.
#
# Destroys the container AND its local slurmd_<node>_var volume -- not just
# `docker stop` -- so the next resume (slurm-resume.sh) always starts from a
# brand new instance with no leftover local state. This mirrors real
# cloud-bursting semantics: a suspended node is a terminated instance, not a
# paused one. /var/spool/slurmd is treated as ephemeral instance storage;
# /home (shared across every node, untouched here) is the equivalent of
# shared network storage that survives an instance being terminated.
set -u
LOG=/var/log/slurm/power-save.log

echo "$(date -Is) suspend: $*" >>"$LOG"
for node in $(scontrol show hostnames "$1"); do
    docker rm -f "$node" >>"$LOG" 2>&1
    docker volume rm "slurm-cluster_slurmd_${node}_var" >>"$LOG" 2>&1
done
