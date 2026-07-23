#!/bin/bash
set -euo pipefail

ROLE="${1:-}"

wait_for_tcp() {
    local host="$1" port="$2" tries=60
    until bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; do
        tries=$((tries - 1))
        if [ "$tries" -le 0 ]; then
            echo "Timed out waiting for ${host}:${port}" >&2
            exit 1
        fi
        sleep 2
    done
    exec 3<&- 3>&- || true
}

setup_munge() {
    # munged is launched as root and drops privileges to the munge user
    # internally; its directory-security check runs before that drop, so
    # the key file and state dirs must be owned by root, not munge.
    install -o root -g root -m 0400 /secrets/munge.key /etc/munge/munge.key
    chown -R root:root /etc/munge /var/lib/munge /var/log/munge /run/munge
    /usr/sbin/munged
}

setup_jwt_key() {
    local dir="$1"
    mkdir -p "$dir"
    install -o slurm -g slurm -m 0600 /secrets/jwt_hs256.key "$dir/jwt_hs256.key"
}

case "$ROLE" in
    slurmdbd)
        setup_munge
        # slurmrestd talks to slurmdbd directly (e.g. TRES lookups behind
        # the partitions/nodes endpoints) using jwt -- see slurmrestd case.
        setup_jwt_key /var/spool/slurmdbd
        wait_for_tcp mysql 3306
        sed -e "s/__MYSQL_USER__/${MYSQL_USER}/" \
            -e "s/__MYSQL_PASSWORD__/${MYSQL_PASSWORD}/" \
            -e "s/__MYSQL_DATABASE__/${MYSQL_DATABASE}/" \
            /secrets/slurmdbd.conf.template > /etc/slurm/slurmdbd.conf
        chown slurm:slurm /etc/slurm/slurmdbd.conf
        chmod 0600 /etc/slurm/slurmdbd.conf
        exec runuser -u slurm -- /usr/sbin/slurmdbd -D -vvv
        ;;

    slurmctld)
        setup_munge
        setup_jwt_key /var/spool/slurmctld
        wait_for_tcp slurmdbd 6819
        chown -R slurm:slurm /var/spool/slurmctld
        exec runuser -u slurm -- /usr/sbin/slurmctld -D -vvv
        ;;

    slurmd)
        setup_munge
        wait_for_tcp controller 6817
        mkdir -p /var/spool/slurmd
        # slurmd must stay root: it launches job steps as the submitting user.
        exec /usr/sbin/slurmd -D -vvv
        ;;

    login)
        setup_munge
        wait_for_tcp controller 6817
        mkdir -p /var/run/sshd
        exec /usr/sbin/sshd -D
        ;;

    slurmrestd)
        setup_munge
        setup_jwt_key /var/spool/slurmctld
        wait_for_tcp controller 6817
        # Root, with the startup safety check disabled via SLURMRESTD_SECURITY
        # (see docker-compose.yml): a JWT-authenticated request names an
        # arbitrary user, and slurmrestd acting on their behalf that way
        # ("pass-through") is only permitted by the *first*-loaded auth
        # plugin (auth_g_thread_config() always calls index 0); with
        # AuthType=auth/munge in slurm.conf that would normally be munge,
        # which refuses this outright. Setting SLURM_JWT here (any value --
        # see src/interfaces/auth.c's auth_g_init(), which swaps in auth/jwt
        # as the effective AuthType whenever this env var is present at
        # startup) makes jwt plugin index 0 for this process only, without
        # touching the munge-based auth every other daemon relies on.
        # (rest_auth/munge isn't built by this source RPM, only jwt/local,
        # hence -a jwt only.)
        exec /usr/sbin/slurmrestd -a jwt -vvv 0.0.0.0:6820
        ;;

    *)
        echo "Usage: entrypoint.sh {slurmdbd|slurmctld|slurmd|login|slurmrestd}" >&2
        exit 1
        ;;
esac
