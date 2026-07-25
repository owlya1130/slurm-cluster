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
        # ResumeProgram/SuspendProgram (slurm-resume.sh/slurm-suspend.sh) run
        # as SlurmUser (slurm) and need to reach the docker.sock bind-mounted
        # in from the host (see docker-compose.yml) to power dynamic[1-2]
        # on/off. The socket's GID varies per host, so it can't be baked into
        # the image -- join (or create) a group matching it at startup.
        if [ -S /var/run/docker.sock ]; then
            DOCKER_GID=$(stat -c %g /var/run/docker.sock)
            DOCKER_GRP=$(getent group "$DOCKER_GID" | cut -d: -f1)
            if [ -z "$DOCKER_GRP" ]; then
                DOCKER_GRP=dockerhost
                groupadd -g "$DOCKER_GID" "$DOCKER_GRP"
            fi
            usermod -aG "$DOCKER_GRP" slurm

            # Auto-provision the elastic pool: dynamic[1-2] in slurm.conf need
            # a matching (stopped) container to already exist before
            # ResumeProgram's `docker start` has anything to find -- without
            # this, sbatch -p dynamic just hangs for ResumeTimeout (60s) and
            # the node gets marked DOWN. dynamic1/dynamic2 are deliberately
            # not `docker compose up -d` services (see docker-compose.yml),
            # so create their shells here instead, every time slurmctld
            # starts. Network/volume names match the `name: slurm-cluster`
            # pinned in docker-compose.yml.
            #
            # If a container by that name already exists but from a
            # different image (e.g. after switching .env to a different
            # Slurm version/OS combo without a `docker compose down -v` in
            # between), replace it -- otherwise dynamic[1-2] would silently
            # keep running the old combo's image.
            for node in dynamic1 dynamic2; do
                EXISTING_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$node" 2>/dev/null || true)
                if [ -n "$EXISTING_IMAGE" ] && [ "$EXISTING_IMAGE" != "$SLURM_IMAGE" ]; then
                    docker rm -f "$node" >/dev/null 2>&1 || true
                    EXISTING_IMAGE=""
                fi
                if [ -z "$EXISTING_IMAGE" ]; then
                    docker create \
                        --name "$node" \
                        --hostname "$node" \
                        --network slurm-cluster_slurm-net \
                        --network-alias "$node" \
                        -v "slurm-cluster_slurmd_${node}_var:/var/spool/slurmd" \
                        -v "slurm-cluster_slurm_home:/home" \
                        "$SLURM_IMAGE" \
                        slurmd
                fi
            done
        fi
        exec runuser -u slurm -- /usr/sbin/slurmctld -D -vvv
        ;;

    slurmd)
        setup_munge
        wait_for_tcp controller 6817
        mkdir -p /var/spool/slurmd
        # slurmd must stay root: it launches job steps as the submitting user.
        # -b: report boot time as slurmd's own start time, not the kernel's
        # real boot time. Containers share the host kernel, so a `docker
        # start` never actually changes that -- without -b, slurmctld's
        # cloud-node resume check (which requires an updated boot time newer
        # than the resume request) never sees one for dynamic[1-2], and the
        # node sits "waiting for boot" until ResumeTimeout every time, no
        # matter how fast slurmd itself comes up and registers.
        exec /usr/sbin/slurmd -D -vvv -b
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
