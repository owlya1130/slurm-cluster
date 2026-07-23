# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A 7-container Docker Compose cluster that builds Slurm 24.05.4 from source (via `rpmbuild -ta`) into one shared image, then runs each Slurm role as a separate container from that image: `mysql`, `slurmdbd`, `controller` (slurmctld), `c1`/`c2` (slurmd compute nodes), `login` (sshd, `testuser`/`testuser`), and `slurmrestd` (JWT-authenticated REST API, `v0.0.40`). It exists to support developing against the Slurm REST API — this is a dev/test cluster, not a production configuration.

## Commands

```bash
# One-time setup: generate munge.key + jwt_hs256.key into secrets/ (gitignored)
./generate-secrets.sh

# Build the shared image (compiles Slurm from source; ~3-5 min first time)
docker compose build

# Start all 7 containers
docker compose up -d

# Check status — mysql should be (healthy), everything else Up
docker compose ps -a
docker compose exec controller sinfo   # expect: debug* partition, 2 idle nodes c[1-2]

# Full reset (wipes job history, slurmctld state, mysql data)
docker compose down -v
docker compose up -d
```

**After editing anything in `config/` or rotating `secrets/*.key`, you must `docker compose build` again — `docker compose restart` is not enough.** See "Config is baked into the image" below.

### CLI smoke tests

```bash
docker compose exec login bash -c 'sbatch --wrap="hostname" -o /home/testuser/out.log'
docker compose exec controller squeue
docker compose exec controller scontrol show partition
docker compose exec controller scontrol show node c1
docker compose exec controller scancel <JOBID>
docker compose exec controller sacct --format=JobID,JobName,State,ExitCode,Elapsed
docker compose exec login bash -c 'srun hostname'
```

### REST API smoke tests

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

**One image, role-selected by command.** `docker/Dockerfile` multi-stage builds Slurm RPMs in a `builder` stage (`rockylinux:9` + `rpmbuild -ta --with slurmrestd`) and installs them into a slim `final` stage. Every service in `docker-compose.yml` uses the same `slurm-cluster:${SLURM_VERSION}` image; `scripts/entrypoint.sh` dispatches on the container's `command` (`slurmdbd|slurmctld|slurmd|login|slurmrestd`) to decide what to actually run (munge setup, wait-for-dependency TCP checks, then `exec` the right daemon).

**Config/secrets are baked into the image at build time (`COPY`), not bind-mounted at runtime.** This is deliberate: some Docker setups (e.g. the devcontainer this was built in, where the Docker daemon runs on a different host/VM) don't allow bind-mounting the repo checkout path (`mounts denied`). Baking in avoids that entirely, at the cost that **any change to `config/*.conf` or the `secrets/*.key` files requires `docker compose build`, not just a restart.**

**Startup dependency chain:** `mysql` → `slurmdbd` → `controller` → `c1`/`c2`/`login`/`slurmrestd`. `entrypoint.sh`'s `wait_for_tcp` polls the upstream port before exec'ing each daemon, so `depends_on` alone (which only checks container-start, not daemon-ready) is backstopped by an explicit wait.

**Dual auth (munge + JWT), and why slurmrestd is special.** `AuthType=auth/munge` is the cluster-wide default; `AuthAltTypes=auth/jwt` lets JWT also be accepted. Slurm's auth framework always uses whichever plugin loaded *first* (`AuthType`) to authorize "act as another user" calls — munge refuses that outright. `SLURM_JWT=daemon` (value irrelevant, only presence matters) is set only on `slurmrestd` in `docker-compose.yml`; Slurm detects it at startup and swaps that process's *own* effective `AuthType` to `auth/jwt` (see upstream `src/interfaces/auth.c`'s `auth_g_init()`), which does allow impersonation. No other daemon gets this env var. Because slurmrestd's effective identity is then JWT, `slurmdbd.conf.template` also needs `AuthAltTypes=auth/jwt` so `slurmdbd` can understand slurmrestd's TRES lookups (used behind `/nodes`, `/partitions`).

**Other non-obvious constraints baked into `config/` and `entrypoint.sh`:**
- `CgroupPlugin=disabled` (`cgroup.conf`) + `ProctrackType=proctrack/linuxproc` (`slurm.conf`): containers have no cgroup delegation and no host systemd/dbus socket for `slurmd` to create a scope on, so cgroups are skipped entirely — no real resource isolation, this is a logical cluster for API dev only.
- `munged` must own its key/state dirs as `root`, not `munge` — its security check runs before it drops privileges internally.
- `slurmrestd` runs as root with `SLURMRESTD_SECURITY=disable_user_check,disable_unshare_sysv,disable_unshare_files` — needed to impersonate arbitrary users and because containers lack `CAP_SYS_ADMIN` for its normal `unshare(2)` sandboxing. Only `rest_auth/jwt` and `rest_auth/local` are built (no `rest_auth/munge`), so `-a jwt` is the only usable REST auth mode.
- `NodeName=c[1-2]` in `slurm.conf` must list every compute container's hostname — add entries there (and a matching service in `docker-compose.yml`) to add compute nodes.

**Version note:** this environment targets Slurm 24.05.4. Production runs 23.02.6, which differs meaningfully in cgroup and slurmrestd permission-check behavior — do not port settings from here to `../slurm-cluster-23.02/` (a separate sibling environment) without re-verifying against that version.

## Secrets

`secrets/munge.key` and `secrets/jwt_hs256.key` are generated locally by `generate-secrets.sh` and gitignored. `.env` holds default dev-only MySQL credentials. None of this is meant for production use.
