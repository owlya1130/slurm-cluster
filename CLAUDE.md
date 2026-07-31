# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A 7-container Docker Compose cluster that builds Slurm from source into one shared image, then runs each Slurm role as a separate container from that image: `mysql`, `slurmdbd`, `controller` (slurmctld), `persistent1`/`persistent2` (slurmd compute nodes), `login` (sshd, `testuser`/`testuser`), and `slurmrestd` (JWT-authenticated REST API). It exists to support developing against the Slurm REST API — this is a dev/test cluster, not a production configuration.

Supports a 2x2 build matrix — Slurm `24.05.4` or `23.02.6` (production's actual version) on `rockylinux9` or `ubuntu24.04` — selected via `.env`'s `SLURM_VERSION`/`BASE_OS_FAMILY`. REST API version follows the Slurm version: `v0.0.40` for 24.05.4, `v0.0.39` for 23.02.6.

## Commands

```bash
# Pick a combo: copy the matching example env file over .env
# (see envs/ for the full list -- e.g. envs/rockylinux-24.05.4.env)
cp envs/rockylinux-24.05.4.env .env

# One-time setup: generate munge.key + jwt_hs256.key into secrets/ (gitignored)
./generate-secrets.sh

# Build the image for the selected combo (compiles Slurm from source; ~1-3 min, Ubuntu a bit longer)
docker compose build

# Start all 7 containers
docker compose up -d

# Check status — mysql should be (healthy), everything else Up
docker compose ps -a
docker compose exec controller sinfo   # expect: persistent*/dynamic partitions, 2 idle nodes persistent[1-2]

# Full reset (wipes job history, slurmctld state, mysql data) -- always do this when switching combos
docker compose down -v
docker compose up -d
```

**After editing anything in `config/` or rotating `secrets/*.key`, you must `docker compose build` again — `docker compose restart` is not enough.** See "Config is baked into the image" below. The image tag encodes both dimensions (`slurm-cluster:${SLURM_VERSION}-${BASE_OS_FAMILY}`), so switching `.env` between combos never collides a stale cached image — but always run `docker compose down -v` first, since a different Slurm version's slurmctld state / mysql schema isn't compatible with another version's.

### Automated test scripts (the acceptance gate)

`scripts/smoke-test.sh` and `scripts/test-all-combos.sh` codify the manual CLI/REST checks below into pass/fail gates. `smoke-test.sh` covers both the fast base-cluster checks and the elastic/cloud-bursting pool (`dynamic[1-2]`) resume/suspend cycle in one run — there is no separate fast-only script, so a full run takes a couple of minutes given `SuspendTime=30`s. **Any new requirement isn't done until these pass** (at minimum `smoke-test.sh` against whatever combo the change touches; run `test-all-combos.sh` when the change could plausibly affect more than one combo).

```bash
# Test whatever combo is currently `docker compose up -d` (assumes it's already up)
scripts/smoke-test.sh

# Test all 4 combos: down -v (+ remove dynamic1/dynamic2) -> switch .env -> build -> up -> smoke-test.sh -> teardown again, per combo
# Restores your original .env when done; prints a combo x PASS/FAIL summary; exits non-zero on any failure
scripts/test-all-combos.sh
```

### Elastic/cloud-bursting pool (`dynamic` partition: `dynamic1`/`dynamic2`)

`persistent[1-2]` and `dynamic[1-2]` live in two separate partitions — `persistent` (the default) and `dynamic` — matching whether a node is always on or powered on/off under `slurmctld`'s control. `dynamic[1-2]` is defined with `State=CLOUD` in `slurm.conf`: it starts powered off, and `slurmctld` calls `ResumeProgram`/`SuspendProgram` (`scripts/slurm-resume.sh`/`slurm-suspend.sh`) whenever pending work needs the extra capacity or a node has been idle `SuspendTime=30`s.

**Every resume builds a brand-new container; every suspend destroys it.** `dynamic1`/`dynamic2` are not `docker-compose.yml` services and are never pre-created — `slurm-resume.sh` runs `docker create` (image, hostname, network, and the `slurmd_dynamic*_var`/`slurm_home` volumes a service block would have used) followed by `docker start`, and `slurm-suspend.sh` runs `docker rm -f` plus `docker volume rm` on its local `slurmd_dynamic*_var` volume. This is deliberate, not just "simplest to implement": it mirrors real cloud-bursting semantics, where a resume is a fresh instance and a suspend terminates it, not merely pausing/waking the same machine — so nothing a job does on `dynamic1` (beyond what lands in the shared `/home`) can leak into the next time `dynamic1` gets resumed. `slurm-resume.sh` reads which image to use from `/etc/slurm-image`, written by `entrypoint.sh`'s `slurmctld` startup case from the `SLURM_IMAGE` env var — it can't just read `$SLURM_IMAGE` directly, because Slurm invokes `ResumeProgram` with its own constructed environment, not slurmctld's.

Because `persistent` is the only `Default=YES` partition, plain `sbatch`/`srun` with no `--partition` flag never touches the dynamic nodes. Anything that should be able to auto-burst onto `dynamic[1-2]` under load must explicitly request both partitions, e.g. `--partition=persistent,dynamic`. A job can also target `--partition=dynamic` alone with no `persistent` fallback — that's a distinct code path (schedulability once the node powers on, not just overflow from an already-saturated partition) and is checked separately. Both are exercised by `scripts/smoke-test.sh`.

```bash
# Nothing to set up manually. Watch it happen: submit enough load to spill
# past persistent[1-2]'s 4 CPUs, then watch dynamic1/dynamic2 appear and get
# destroyed again in `docker ps -a` / sinfo's powered-down ("~") state.
docker compose exec controller sinfo -N -o "%N %t"
docker compose exec controller cat /var/log/slurm/power-save.log
```

**This requires the `controller` container to hold `/var/run/docker.sock`** (see docker-compose.yml), which is root-equivalent control over the host's Docker daemon — acceptable for this local dev/test cluster, not a pattern to carry into anything resembling production. Because `dynamic1`/`dynamic2` and their volumes are always fully destroyed by `slurm-suspend.sh` once idle, there is normally nothing left for teardown to find; `scripts/test-all-combos.sh`'s `teardown` helper still runs `docker rm -f dynamic1 dynamic2` / `docker volume rm slurm-cluster_slurmd_dynamic1_var slurm-cluster_slurmd_dynamic2_var` defensively, in case a test run was interrupted mid-cycle.

### LDAP identity server & clients

An `ldap` service (`osixia/openldap`) provides centralized identity for the cluster. Every role container built from `slurm-cluster:*` (`slurmdbd`, `controller`, `persistent1`/`persistent2`, `login`, `slurmrestd`, and dynamically-created `dynamic1`/`dynamic2`) is an LDAP client of it — `config/nslcd.conf` (baked into the image, identical across all 4 combos) points `nslcd` at `ldap://ldap:389`/`dc=cluster,dc=local`, and `scripts/entrypoint.sh`'s `setup_ldap_client()` (called by every role) waits for the LDAP port and starts `nslcd` before the role's own daemon.

**Users and groups are not auto-seeded** — there is no seed file or init container. Manage them with the `scripts/ldap/` wrappers (`useradd`/`groupadd`-style CLI on top of `ldapadd`/`ldapmodify`/`ldapdelete`/`getent`) — see **`scripts/ldap/README.md`** for the full command reference; quick taste:

```bash
scripts/ldap/groupadd.sh researchers                              # auto-picks the next free gid (3000+)
scripts/ldap/useradd.sh -g researchers -c "Alice Wang" alice      # auto-picks the next free uid; prompts for a password if -p omitted
scripts/ldap/users.sh                                             # list/query -- see README for details
```

Once added, a user is resolvable cluster-wide (`getent passwd alice` on any node) and can SSH into `login` with their LDAP password. Under the hood these scripts add plain `posixGroup`/`inetOrgPerson`+`posixAccount`+`shadowAccount` LDIF entries against `cn=admin,dc=cluster,dc=local` (using `LDAP_ADMIN_PASSWORD` from `.env`, same plaintext-dev-credential convention as `MYSQL_ROOT_PASSWORD`) — for anything the wrappers don't cover, `docker compose exec ldap ldapadd/ldapmodify/ldapdelete -x -D cn=admin,dc=cluster,dc=local -w "$LDAP_ADMIN_PASSWORD" ...` against that same schema works directly (see the README for a full example LDIF).

**Why `nslcd` binds as admin, not anonymously:** `osixia/openldap`'s default ACL is `to * by self read by dn="cn=admin,dc=cluster,dc=local" write by * none` — anonymous has *no* read access to ordinary entries (confirmed empirically: an anonymous `ldapsearch` against the base DN returns "No such object", not an empty result, since OpenLDAP hides existence on access-denied rather than exposing a permission error). So `nslcd`'s NSS lookups (`config/nslcd.conf.template`, rendered by `setup_ldap_client()`) bind as `cn=admin,dc=cluster,dc=local` using `LDAP_ADMIN_PASSWORD`. PAM authentication (`pam_ldap.so`, wired into `/etc/pam.d/sshd`) is separate and still binds as the authenticating user's own DN with their supplied password, not admin.

This means `LDAP_ADMIN_PASSWORD` *does* have to reach every client container, including `dynamic1`/`dynamic2` — handled the same way as `SLURM_IMAGE`/`/etc/slurm-image`: `docker-compose.yml` passes it as an env var to every compose-managed role, and `entrypoint.sh`'s `slurmctld` case additionally writes it to `/etc/slurm-ldap-admin-password` (mode 0600) for `scripts/slurm-resume.sh` to read back out and pass to `docker create -e LDAP_ADMIN_PASSWORD=...` when building `dynamic1`/`dynamic2`, since Slurm invokes `ResumeProgram` with its own constructed environment, not slurmctld's.

**PAM, not just NSS:** both Dockerfiles prepend `auth sufficient pam_ldap.so`, `account [default=bad success=ok user_unknown=ignore] pam_ldap.so`, and `session optional pam_mkhomedir.so` to **both** `/etc/pam.d/sshd` and `/etc/pam.d/su` (only `login` actually runs `sshd`, but the edit is baked into the shared image so it's harmless elsewhere) — this is what lets an LDAP-only user SSH into `login` with their LDAP password (or `su` to another LDAP account from an already-authenticated session) and get a home directory auto-created on the shared `slurm_home` volume on first login, not just have their uid/gid resolve. Other PAM-consuming services (`sudo`, `login`(1), etc.) are untouched — only `sshd`/`su` were identified as needed so far; extend the same `for f in sshd su; do ...; done` pattern in both Dockerfiles if another one comes up.

`dc=cluster,dc=local` is a fixed constant of this repo's dev config — it appears in both `docker-compose.yml`'s `ldap` service and `config/nslcd.conf`, and the two must stay in sync if it's ever changed (same "keep it in sync across files" pattern as `slurm.conf`'s `NodeName` needing to match `docker-compose.yml` service names).

`smoke-test.sh` checks: cluster readiness (2 idle nodes), no exited containers, mysql healthy, ldap healthy + anonymous `ldapsearch` against the base DN + `nslcd` running on every role container (structural checks only — there's no seeded user/group to assert on by name), a full `sbatch`/`sacct` round trip, a full REST round trip (ping/nodes/partitions/job submit-query-cancel/slurmdb jobs), and the elastic pool (dynamic1/dynamic2 don't exist yet, an overflow job mix that forces `ResumeProgram` to build them, a job pinned to `--partition=dynamic` alone, all jobs completing, and `SuspendProgram` destroying both again). It determines the REST API version by running `sinfo -V` and mapping the Slurm version to its REST version (`24.05.x` → `v0.0.40`, `23.02.x` → `v0.0.39`) — **not** by parsing `/openapi/v3`'s path listing, which is unreliable: on 24.05.4 that document only lists `v0.0.39` paths even though `v0.0.40` also works and is the version actually reported in responses' `meta.slurm.release`.

### CLI smoke tests

```bash
docker compose exec login bash -c 'sbatch --wrap="hostname" -o /home/testuser/out.log'
docker compose exec controller squeue
docker compose exec controller scontrol show partition
docker compose exec controller scontrol show node persistent1
docker compose exec controller scancel <JOBID>
docker compose exec controller sacct --format=JobID,JobName,State,ExitCode,Elapsed
docker compose exec login bash -c 'srun hostname'

# LDAP (see "LDAP identity server & clients" above, and scripts/ldap/README.md)
scripts/ldap/groupadd.sh researchers
scripts/ldap/useradd.sh -g researchers -c "Alice Wang" alice
scripts/ldap/users.sh
scripts/ldap/groups.sh
docker compose exec controller getent passwd alice
docker compose exec login id alice
ssh -p 2222 alice@localhost   # password auth via pam_ldap; home dir auto-created via pam_mkhomedir
```

### REST API smoke tests

URL path version depends on the active combo: `v0.0.40` for 24.05.4, `v0.0.39` for 23.02.6 (examples below use `v0.0.40`).

```bash
TOKEN=$(docker compose exec controller runuser -u testuser -- scontrol token username=testuser | cut -d= -f2)

curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/ping | jq
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/nodes | jq
curl -s -X POST -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     -H "Content-Type: application/json" \
     -d '{"script": "#!/bin/bash\nsleep 10\nhostname", "job": {"name": "rest-job", "tasks": 1, "current_working_directory": "/tmp", "environment": {"PATH": "/bin:/usr/bin"}}}' \
     http://localhost:6820/slurm/v0.0.40/job/submit | jq
# accounting history lives under /slurmdb, not /slurm
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurmdb/v0.0.40/jobs | jq

# if the compiled Slurm/openapi version ever changes, re-discover paths:
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/openapi/v3 | jq 'keys'
docker compose exec slurmrestd slurmrestd -s list
```

If `localhost:6820`/`localhost:2222` aren't reachable from your shell but `docker compose exec controller curl http://slurmrestd:6820/...` works, it's a port-forwarding/Docker-context issue, not a cluster problem.

## Architecture

**One image per (OS, Slurm version) combo, role-selected by command.** `docker/Dockerfile.rockylinux` (`rockylinux:9` + `rpmbuild -ta --with slurmrestd`, builder stage produces RPMs installed into final) and `docker/Dockerfile.ubuntu` (`ubuntu:24.04` + plain `./configure --prefix=/usr && make install`, since Slurm's bundled `debian/` packaging dir only exists from the 23.11 release onward — it's absent from the 23.02.6 tarball this repo also targets, so autotools is used for both versions instead) both take the same `ARG SLURM_VERSION` and converge on an identical final-stage contract (binary paths, dirs, users), so `scripts/entrypoint.sh` and `config/` are shared unmodified across all 4 combos. `docker-compose.yml` picks the Dockerfile via `.env`'s `BASE_OS_FAMILY` (`dockerfile: docker/Dockerfile.${BASE_OS_FAMILY}`). Every service uses the same `slurm-cluster:${SLURM_VERSION}-${BASE_OS_FAMILY}` image; `scripts/entrypoint.sh` dispatches on the container's `command` (`slurmdbd|slurmctld|slurmd|login|slurmrestd`) to decide what to actually run (munge setup, wait-for-dependency TCP checks, then `exec` the right daemon).

**Config/secrets are baked into the image at build time (`COPY`), not bind-mounted at runtime.** This is deliberate: some Docker setups (e.g. the devcontainer this was built in, where the Docker daemon runs on a different host/VM) don't allow bind-mounting the repo checkout path (`mounts denied`). Baking in avoids that entirely, at the cost that **any change to `config/*.conf` or the `secrets/*.key` files requires `docker compose build`, not just a restart.**

**Startup dependency chain:** `mysql` → `slurmdbd` → `controller` → `persistent1`/`persistent2`/`login`/`slurmrestd`. `entrypoint.sh`'s `wait_for_tcp` polls the upstream port before exec'ing each daemon, so `depends_on` alone (which only checks container-start, not daemon-ready) is backstopped by an explicit wait. `ldap` sits outside this chain (independent of `mysql`/`slurmdbd`) but every one of those role containers also `depends_on: ldap: condition: service_healthy` and waits for it in `entrypoint.sh`'s `setup_ldap_client()`, since every role is an LDAP client (see "LDAP identity server & clients" above).

**Dual auth (munge + JWT), and why slurmrestd is special.** `AuthType=auth/munge` is the cluster-wide default; `AuthAltTypes=auth/jwt` lets JWT also be accepted. Slurm's auth framework always uses whichever plugin loaded *first* (`AuthType`) to authorize "act as another user" calls — munge refuses that outright. `SLURM_JWT=daemon` (value irrelevant, only presence matters) is set only on `slurmrestd` in `docker-compose.yml`; Slurm detects it at startup and swaps that process's *own* effective `AuthType` to `auth/jwt` (see upstream `src/interfaces/auth.c`'s `auth_g_init()`), which does allow impersonation. No other daemon gets this env var. Because slurmrestd's effective identity is then JWT, `slurmdbd.conf.template` also needs `AuthAltTypes=auth/jwt` so `slurmdbd` can understand slurmrestd's TRES lookups (used behind `/nodes`, `/partitions`).

**Other non-obvious constraints baked into `config/` and `entrypoint.sh`:**
- `CgroupPlugin=cgroup/v1` (`cgroup.conf`) + `ProctrackType=proctrack/linuxproc` (`slurm.conf`): containers have no cgroup delegation. `CgroupPlugin=disabled` would be the simplest way to skip cgroups entirely, but that value only exists from Slurm 23.11+ — 23.02.6 (also targeted here) only ships `cgroup/v1`/`cgroup/v2` plugins, and `autodetect` picks `cgroup/v2`, which tries to reach the host systemd/dbus bus to create a scope and fails in a container. `cgroup/v1` manipulates cgroupfs directly instead, so it initializes cleanly on both versions — no real resource isolation either way, this is a logical cluster for API dev only.
- `TaskPlugin=task/none`, not the default `task/affinity`: `task/affinity` calls `sched_setaffinity()` to pin job tasks to CPU cores, which fails with `EPERM` in these containers (no `CAP_SYS_NICE`). That failure races with slurmd's exec-wait synchronization pipe and can either abort the launch (`Slurmd could not execve job`, draining the node) or — worse — report the job `COMPLETED`/`ExitCode=0:0` **without ever running the user's script at all** (confirmed: a job whose script was only `exit 1` came back `COMPLETED 0:0` with `RunTime=0` and no script output). Found via a ~600-job stress test (mixed content: normal/failing/timing-out/CPU-bound/memory-bound/array/multi-step, across `persistent`/`dynamic`/both) submitted as an LDAP user — `task/none` skips the syscall entirely and eliminates it (re-running the same mix afterward: zero drain events, every job in its correct terminal state including the intentionally-`FAILED`/`TIMEOUT` ones). No real per-core isolation to preserve here anyway, same reasoning as `CgroupPlugin` above.
- `munged` must own its key/state dirs as `root`, not `munge` — its security check runs before it drops privileges internally.
- `slurmrestd` runs as root with `SLURMRESTD_SECURITY=disable_user_check,disable_unshare_sysv,disable_unshare_files` — needed to impersonate arbitrary users and because containers lack `CAP_SYS_ADMIN` for its normal `unshare(2)` sandboxing. Only `rest_auth/jwt` and `rest_auth/local` are built (no `rest_auth/munge`), so `-a jwt` is the only usable REST auth mode. Confirmed unchanged between 24.05.4 and 23.02.6.
- `NodeName=persistent[1-2]` in `slurm.conf` must list every compute container's hostname — add entries there (and a matching service in `docker-compose.yml`) to add compute nodes.
- The `dynamic[1-2]` elastic pool (see "Elastic/cloud-bursting pool" above) relies on its Slurm `NodeName`s matching Docker container names 1:1 (`scontrol show hostnames` is the only "mapping" involved — see `slurm-resume.sh`) — keep the `--name`/`--hostname` values in `scripts/slurm-resume.sh`'s `docker create` in sync with any `NodeName=dynamic[...]` change. The static `docker` CLI baked into the image (both Dockerfiles, `DOCKER_CLI_VERSION` build arg) exists only to support this (it's what `slurm-resume.sh`/`slurm-suspend.sh` use).
- In `docker/Dockerfile.ubuntu`: Ubuntu's `/bin/sh` is `dash`, not `bash` — the bashism `&>/dev/null` in a `RUN` guard silently backgrounds the command instead of redirecting it (dash has no `&>`), which broke the `id slurm || useradd ...` guard until rewritten as POSIX `(id slurm >/dev/null 2>&1) || useradd ...`. Also, Slurm's `--with-mysql_config=PATH` flag wants the *directory containing* the `mariadb_config`/`mysql_config` binary (`/usr/bin`), not the binary's own path or a prefix dir.

**Version note:** all 4 combos (24.05.4/23.02.6 x rockylinux/ubuntu) are built and smoke-tested (CLI: sinfo/sbatch/squeue/sacct; REST: ping/nodes/partitions/job submit-query-cancel/slurmdb jobs). The only behavioral difference found between 24.05.4 and 23.02.6 was the `CgroupPlugin` value above — everything else in `config/` and `entrypoint.sh` is shared unmodified across all 4 combos.

## Secrets

`secrets/munge.key` and `secrets/jwt_hs256.key` are generated locally by `generate-secrets.sh` and gitignored. `.env` holds default dev-only MySQL and LDAP admin credentials (`MYSQL_ROOT_PASSWORD`, `LDAP_ADMIN_PASSWORD`). None of this is meant for production use.
