# syntax=docker/dockerfile:1
#
# Multi-role Slurm image (controller / login / compute / slurmrestd).
# Slurm is compiled from source into RPMs (rpmbuild -ta), then installed,
# so every role shares one image and one exact Slurm version.

FROM rockylinux:9 AS builder

ARG SLURM_VERSION=24.05.4
ENV SLURM_VERSION=${SLURM_VERSION}

RUN dnf install -y epel-release dnf-plugins-core && \
    dnf config-manager --set-enabled crb && \
    dnf install -y \
        gcc gcc-c++ make rpm-build wget bzip2 \
        autoconf automake libtool \
        perl perl-devel perl-ExtUtils-MakeMaker \
        python3 python3-devel \
        munge munge-libs munge-devel \
        mariadb-devel \
        openssl openssl-devel \
        pam-devel numactl-devel hwloc-devel \
        readline-devel ncurses-devel lz4-devel zlib-devel \
        json-c-devel http-parser-devel libjwt-devel libyaml-devel \
        dbus-devel \
    && dnf clean all

WORKDIR /build
RUN wget -q https://download.schedmd.com/slurm/slurm-${SLURM_VERSION}.tar.bz2 && \
    rpmbuild -ta --with slurmrestd slurm-${SLURM_VERSION}.tar.bz2 && \
    mkdir -p /rpms && \
    find /root/rpmbuild/RPMS -name '*.rpm' ! -name '*debuginfo*' ! -name '*debugsource*' -exec cp {} /rpms \;


FROM rockylinux:9 AS final

RUN dnf install -y epel-release dnf-plugins-core && \
    dnf config-manager --set-enabled crb && \
    dnf install -y \
        munge munge-libs \
        mariadb-connector-c \
        openssl-libs pam numactl-libs hwloc-libs \
        readline ncurses-libs lz4 zlib \
        json-c http-parser libjwt libyaml \
        dbus-libs \
        perl python3 \
        openssh-server openssh-clients \
        hostname iproute procps-ng which vim-minimal passwd \
        mariadb \
    && dnf clean all

COPY --from=builder /rpms /rpms
RUN rpm -Uvh --nodeps /rpms/*.rpm && rm -rf /rpms

# Consistent slurm system user (created by the RPM scriptlets, but make sure
# it exists even if that ever changes) and one demo login-node user shared
# by every container so job steps can run as a real, resolvable UID.
RUN id slurm &>/dev/null || useradd -r -m -d /var/lib/slurm -s /sbin/nologin slurm && \
    useradd -u 2000 -m -s /bin/bash testuser && \
    echo 'testuser:testuser' | chpasswd && \
    ssh-keygen -A

RUN mkdir -p /etc/slurm /var/spool/slurmctld /var/spool/slurmd /var/spool/slurmdbd \
        /var/log/slurm /run/munge /var/lib/munge /var/log/munge && \
    chown slurm:slurm /var/spool/slurmctld /var/spool/slurmdbd /var/log/slurm && \
    chown munge:munge /run/munge /var/lib/munge /var/log/munge

COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# Config and secrets are baked into the image (rather than bind-mounted at
# runtime) so the compose file works under Docker setups where the daemon's
# host filesystem doesn't include this repo's checkout path (e.g. Docker
# Desktop file-sharing, remote/devcontainer docker contexts). Dev/test only:
# secrets/ is gitignored, so a real deployment must not build on top of it.
RUN mkdir -p /secrets
COPY config/slurm.conf /etc/slurm/slurm.conf
COPY config/cgroup.conf /etc/slurm/cgroup.conf
COPY config/slurmdbd.conf.template /secrets/slurmdbd.conf.template
COPY secrets/munge.key /secrets/munge.key
COPY secrets/jwt_hs256.key /secrets/jwt_hs256.key

EXPOSE 6817 6818 6819 6820 22

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
