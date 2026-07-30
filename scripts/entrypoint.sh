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

setup_ldap_client() {
    # Every role is an LDAP client (see config/nslcd.conf.template -- baked
    # in, points at the `ldap` service by its compose hostname). NSS lookups
    # bind as admin (LDAP_ADMIN_PASSWORD): the ldap server's default ACL is
    # `to * by self read by dn="cn=admin,..." write by * none`, so anonymous
    # has no read access to ordinary entries. PAM auth (pam_ldap.so, see
    # /etc/pam.d/sshd) separately binds as the authenticating user's own DN
    # with their supplied password, not admin.
    wait_for_tcp ldap 389
    sed -e "s/__LDAP_ADMIN_PASSWORD__/${LDAP_ADMIN_PASSWORD}/" \
        /secrets/nslcd.conf.template > /etc/nslcd.conf
    chown root:root /etc/nslcd.conf
    chmod 0600 /etc/nslcd.conf
    mkdir -p /var/run/nslcd
    /usr/sbin/nslcd
}

case "$ROLE" in
    slurmdbd)
        setup_munge
        setup_ldap_client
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
        setup_ldap_client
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
            # getent exits non-zero when no group owns this GID (the normal
            # case on a host whose docker.sock GID isn't already present in
            # this container's /etc/group) -- under set -e/pipefail that
            # would otherwise abort the script before the fallback below
            # ever runs, so the failure must be swallowed here.
            DOCKER_GRP=$(getent group "$DOCKER_GID" | cut -d: -f1) || true
            if [ -z "$DOCKER_GRP" ]; then
                DOCKER_GRP=dockerhost
                groupadd -g "$DOCKER_GID" "$DOCKER_GRP"
            fi
            usermod -aG "$DOCKER_GRP" slurm

            # slurm-resume.sh needs to know which image to `docker create`
            # dynamic[1-2] from (see its comments for why every resume builds
            # a brand new container rather than reusing one). It runs as
            # SlurmUser, invoked by slurmctld as ResumeProgram -- Slurm does
            # not pass its own process environment through to that program,
            # so $SLURM_IMAGE (set via docker-compose.yml on this container)
            # has to be handed off through a file instead of relying on env
            # inheritance.
            echo "$SLURM_IMAGE" > /etc/slurm-image

            # Same hand-off problem for LDAP_ADMIN_PASSWORD: dynamic[1-2] are
            # LDAP clients too (setup_ldap_client, run via their own
            # entrypoint.sh slurmd case), but slurm-resume.sh's `docker
            # create` has no other way to pass it into them than reading it
            # back out of a file here.
            # slurm-resume.sh runs as SlurmUser (slurm), not root, so this
            # has to be readable by slurm specifically -- 0600 root:root
            # (the obvious "secret file" choice) would silently deny it via
            # `cat ... 2>/dev/null`, leaving nslcd.conf's bindpw empty.
            echo "$LDAP_ADMIN_PASSWORD" > /etc/slurm-ldap-admin-password
            chown slurm:slurm /etc/slurm-ldap-admin-password
            chmod 0400 /etc/slurm-ldap-admin-password
        fi
        exec runuser -u slurm -- /usr/sbin/slurmctld -D -vvv
        ;;

    slurmd)
        setup_munge
        setup_ldap_client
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
        setup_ldap_client
        wait_for_tcp controller 6817
        mkdir -p /var/run/sshd
        exec /usr/sbin/sshd -D
        ;;

    slurmrestd)
        setup_munge
        setup_ldap_client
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
