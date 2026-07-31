# Deploying `login` + `slurmrestd` against a production Slurm cluster

This is a recipe for running only the `login` (SSH entry point) and
`slurmrestd` (REST API) roles from this repo's image against a **real**
production Slurm cluster whose `controller`/`slurmdbd`/`slurmd` already run
natively on VMs — not for standing up the full dev cluster described
elsewhere in this repo.

**Why this is lower-risk than containerizing the whole cluster:** neither
`login` nor `slurmrestd` execute user jobs — job execution stays on the
production VMs' real `slurmd`, with whatever real cgroup/resource-isolation
setup that environment already has. These two roles are just RPC
clients/gateways talking to the existing controller, so this repo's
dev-only compromises around job isolation (`CgroupPlugin=cgroup/v1`,
`ProctrackType=proctrack/linuxproc`, `TaskPlugin=task/none` — see
CLAUDE.md's "Other non-obvious constraints") are irrelevant here; nothing
in this recipe touches how jobs actually run.

**No Dockerfile or `entrypoint.sh` changes are needed.** `config/` and
`secrets/` are baked into the image at build time only because *this repo's
own devcontainer* can't bind-mount its checkout path into the Docker
daemon — that's a dev-environment-specific limitation, not a property of
the image itself. A real VM's Docker daemon can bind-mount normally, and a
runtime bind mount always overrides whatever the image baked in at that
path — so the same image already supports this without modification;
this document is just about which paths to override and with what.

## Prerequisites

Confirmed workable for this environment:
- Production `munge.key` can be bind-mounted in.
- Production has an NFS-shared Slurm config directory that can be
  bind-mounted to `/etc/slurm`.
- Production Slurm version is **23.02.6** (one of this repo's supported
  combos — no version-skew concerns).
- Firewall already permits reaching the production controller (6817) and
  `slurmdbd` (6819).
- Production has an LDAP server.
- Production's `slurmdbd.conf` already has `AuthAltTypes=auth/jwt` —
  `slurmrestd`'s JWT impersonation model can talk to it directly.

Still need to gather, outside this repo's control:
- The real `munge.key` file (must match every other node in the production
  cluster).
- The real `jwt_hs256.key` file — must be the **same** JWT signing key
  production's `slurmdbd`/`slurmctld` already use, since `AuthAltTypes=auth/jwt`
  is already enabled there.
- The real path to the NFS Slurm config directory (containing `slurm.conf`
  at minimum).
- Production LDAP's URI and base DN, and whether it allows **anonymous**
  reads of `posixAccount`/`posixGroup` attributes (most real corporate LDAP
  deployments do, unlike this repo's dev `osixia/openldap` service, whose
  default ACL denies anonymous read — see CLAUDE.md). If anonymous read
  isn't allowed, a dedicated **read-only** service account — not the LDAP
  admin DN.
- The real hostname/IP of the production controller.

## Build the image

Reuse the existing build, pinned to the production version:

```bash
docker build -f docker/Dockerfile.<rockylinux|ubuntu> \
    --build-arg SLURM_VERSION=23.02.6 \
    -t <your-registry>/slurm-cluster:23.02.6-<family> .
```

(Or `cp envs/rockylinux-23.02.6.env .env && docker compose build` if
building from a checkout of this repo — the two are equivalent.) Pick
whichever OS family matches your ops team's usual base image; it doesn't
need to match the production VMs' own OS since it's fully containerized.

Transfer the image however your org normally does this (`docker save`
piped to the target host, or push/pull through an internal registry) — not
prescribed here.

### Cross-architecture builds

Building on one architecture and running on another is a real trap here:
this image tag alone (`slurm-cluster:${SLURM_VERSION}-${BASE_OS_FAMILY}`)
says nothing about architecture, and neither `rockylinux:9`/`ubuntu:24.04`
(the base images) nor the Slurm-from-source build fail loudly on a
mismatch at push time — it only shows up when the container fails to
start on the target machine (`exec format error`), or worse, silently.
This bites in particular if you build in an environment whose host
architecture differs from where you'll actually run the image (e.g. an
Apple Silicon devcontainer vs. an x86_64 production host).

Both Dockerfiles already handle either architecture correctly (the static
`docker` CLI download detects `uname -m` at build time — see the
`DOCKER_CLI_VERSION` `RUN` block in each Dockerfile), so cross-building is
just a matter of asking for the right platform:

```bash
docker buildx build --platform linux/amd64 \
    -f docker/Dockerfile.<rockylinux|ubuntu> \
    --build-arg SLURM_VERSION=23.02.6 \
    -t <image>:23.02.6-<family> --load .
```
(Building for a different architecture than the host runs under QEMU
emulation — compiling Slurm from source this way can take substantially
longer than a native build, easily 30+ minutes.)

If pushing to a registry that supports multi-arch manifests (Docker Hub,
GHCR, etc.), build and push both platforms under **one** tag instead of
picking just one:
```bash
docker buildx build --platform linux/amd64,linux/arm64 \
    -f docker/Dockerfile.<rockylinux|ubuntu> \
    --build-arg SLURM_VERSION=23.02.6 \
    -t <your-dockerhub-user>/slurm-cluster:23.02.6-<family> \
    --push .
```
`docker pull` on any machine then transparently resolves to the matching
architecture — no manual tracking needed. If you'd rather keep the
architecture visible in the tag name itself (e.g. for a plain `docker
save`/`scp` transfer, or distinct tags on the same registry), tag it
explicitly using the image's own recorded architecture rather than
guessing from the build host:
```bash
IMAGE=slurm-cluster:23.02.6-ubuntu
docker tag "$IMAGE" "${IMAGE}-$(docker image inspect "$IMAGE" --format '{{.Architecture}}')"
```

## Files to prepare on the production side

1. The real `munge.key`.
2. The real `jwt_hs256.key`.
3. A production `nslcd.conf.template`, adapted from this repo's
   `config/nslcd.conf.template`:
   ```
   uid nslcd
   gid nslcd
   uri ldap://<production-ldap-host>:389
   base <production-base-dn>
   ```
   Only add `binddn`/`bindpw <production LDAP bind DN>` /
   `__LDAP_ADMIN_PASSWORD__` lines if production's LDAP does **not** allow
   anonymous reads. If it does, leave those two lines out entirely — see
   the env var note below either way.

## `docker run`

Two important details that are easy to miss, because they're not
configurable via any of the files above — `scripts/entrypoint.sh` hardcodes
them:

- **Both `login` and `slurmrestd` wait on a host literally named
  `controller` (port 6817)** before starting (`wait_for_tcp controller
  6817`), and **every role's LDAP setup waits on a host literally named
  `ldap` (port 389)** (`wait_for_tcp ldap 389` inside `setup_ldap_client`) —
  these hostnames aren't read from any config file, they're hardcoded in
  `entrypoint.sh`. Without a matching `--add-host`, the container will hang
  for ~120s and exit with `Timed out waiting for controller:6817` (or
  `ldap:389`) no matter what's in your bind-mounted `slurm.conf`/
  `nslcd.conf.template`.
- **`LDAP_ADMIN_PASSWORD` must always be set as an environment variable,
  even to an empty string**, whether or not production's LDAP needs a bind
  password. `entrypoint.sh` runs under `set -u`; `setup_ldap_client()`
  references `${LDAP_ADMIN_PASSWORD}` unconditionally to render
  `nslcd.conf.template`, so a genuinely *unset* (not just empty) variable
  crashes the container at startup regardless of whether your template
  even contains the `__LDAP_ADMIN_PASSWORD__` placeholder.

**`login`:**
```bash
docker run -d --name slurm-login \
  --add-host=controller:<production-controller-ip> \
  --add-host=ldap:<production-ldap-ip> \
  -p 22:22 \
  -v /path/to/real/munge.key:/secrets/munge.key:ro \
  -v /nfs/slurm-config:/etc/slurm:ro \
  -v /path/to/prod-nslcd.conf.template:/secrets/nslcd.conf.template:ro \
  -e LDAP_ADMIN_PASSWORD="<value, or empty string if LDAP allows anonymous reads>" \
  <image> login
```

**`slurmrestd`:**
```bash
docker run -d --name slurm-restd \
  --add-host=controller:<production-controller-ip> \
  --add-host=ldap:<production-ldap-ip> \
  -p 6820:6820 \
  -v /path/to/real/munge.key:/secrets/munge.key:ro \
  -v /path/to/real/jwt_hs256.key:/secrets/jwt_hs256.key:ro \
  -v /nfs/slurm-config:/etc/slurm:ro \
  -v /path/to/prod-nslcd.conf.template:/secrets/nslcd.conf.template:ro \
  -e LDAP_ADMIN_PASSWORD="<value, or empty string if LDAP allows anonymous reads>" \
  -e SLURM_JWT=daemon \
  -e SLURMRESTD_SECURITY=disable_unshare_sysv,disable_unshare_files,disable_user_check \
  <image> slurmrestd
```

`SLURM_JWT=daemon`'s value is arbitrary — only its *presence* matters (see
`entrypoint.sh`'s `slurmrestd` case for why). `SLURMRESTD_SECURITY` /
running as root is this repo's simplest option, works in any environment.
If your container platform's policy allows granting capabilities:
- `CAP_SETUID` + `CAP_SETGID` are the actual minimum needed for JWT
  impersonation (acting as an arbitrary authenticated user) — with those
  granted, `slurmrestd` can run as a non-root user instead of root and drop
  `disable_user_check`.
- `CAP_SYS_ADMIN` (broad, treat as a real tradeoff, not a free upgrade)
  additionally lets `slurmrestd` do its normal per-connection `unshare(2)`
  sandboxing — with it, drop `disable_unshare_sysv,disable_unshare_files`
  too.
- Either way, put a TLS-terminating reverse proxy (nginx/Envoy/etc.) in
  front before exposing this beyond a trusted internal network — the
  container's own listener is plain HTTP.

## Verification

- `docker exec slurm-login sinfo` / `squeue` — resolves the real
  production controller and shows the real cluster's nodes/partitions.
- `docker exec slurm-login getent passwd <a real production user>` —
  confirms `nslcd` resolves against production LDAP.
- `ssh <production-user>@<login-container-host>` — confirms PAM+LDAP
  password login. Note: production home directories are presumably
  NFS-shared already, not a Docker-managed volume like the dev cluster's
  `slurm_home` — `pam_mkhomedir` is a no-op when the home directory already
  exists, so this should just work, but don't assume this container
  "owns" or provisions home directories the way the dev cluster's does.
- `curl -H "X-SLURM-USER-NAME: <user>" -H "X-SLURM-USER-TOKEN: <token>" http://slurm-restd:6820/slurm/v0.0.39/ping`
  — confirms the JWT path reaches the real `slurmctld`.
- `curl ... http://slurm-restd:6820/slurmdb/v0.0.39/jobs` — confirms JWT
  impersonation also works against `slurmdbd` specifically (the direct
  test of whether production's `AuthAltTypes=auth/jwt` is really in
  effect, since `/nodes`/`/partitions` route TRES lookups through
  `slurmdbd` too).

## Explicitly out of scope

- `controller`/`slurmdbd`/`slurmd` are not touched — they keep running
  natively on production VMs.
- This repo's dev `docker-compose.yml` and its `ldap` service are not part
  of this recipe — production LDAP is an existing service the user already
  operates.
- `scripts/ldap/*.sh` are management tools for this repo's own dev LDAP
  instance; they have no bearing on production's LDAP.
