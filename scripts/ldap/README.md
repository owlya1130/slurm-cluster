# scripts/ldap/ -- LDAP user/group management

`useradd`/`groupadd`-style wrappers around the cluster's `ldap` service (see
CLAUDE.md's "LDAP identity server & clients" for the architecture). Users
and groups are **not** auto-seeded — this is the intended way to manage
them instead of hand-writing LDIF.

Run these from the repo root, on the host (same as `scripts/smoke-test.sh`)
— not inside any container. They call `docker compose exec` internally, so
the cluster (`docker compose up -d`, at least the `ldap` and `controller`
services) must already be running, and `.env` must have `LDAP_ADMIN_PASSWORD`
set (it does by default — see `envs/*.env`).

`lib.sh` is a shared library sourced by the other scripts (bind/DN helpers,
next-free-id lookup) — not meant to be run directly.

## Commands

### `groupadd.sh [-g GID] GROUPNAME`
Creates a `posixGroup`. `-g` omitted → auto-picks the next free `gidNumber`
(starting at 3000, to stay clear of the image's built-in `testuser` at uid
2000 and system accounts).

```bash
scripts/ldap/groupadd.sh researchers          # -> gid 3000 (or next free)
scripts/ldap/groupadd.sh -g 4000 admins       # explicit gid
```

### `useradd.sh [-g GROUP] [-u UID] [-c "Full Name"] [-p PASSWORD] [-s SHELL] USERNAME`
Creates an `inetOrgPerson`+`posixAccount`+`shadowAccount`. `-g` omitted →
**user private group**: a group named after `USERNAME` is used as the
primary group, created automatically if it doesn't exist yet (same default
as `useradd` on Fedora/RHEL/Rocky). `-g` given explicitly → that group
must already exist — errors with a clear message (not a raw LDAP error) if
it doesn't; an explicit `-g` that doesn't resolve is treated as a typo, not
auto-created (create it first with `groupadd.sh` if you really meant a new
group). `-u` omitted → auto-picks the next free `uidNumber` (3000+). `-p` omitted →
prompts interactively (`read -s`, not left in shell history). `-c` omitted
→ `cn`/`sn` default to the username. `-s` defaults to `/bin/bash` and
**must be an absolute path** (`/bin/bash`, not `bash`) — `sshd`/`su` `exec`
the `loginShell` value directly rather than searching `$PATH` for it, so a
bare command name silently breaks every future login as that user; a
non-absolute `-s` is rejected up front instead. `homeDirectory` is always
`/home/USERNAME`.

```bash
scripts/ldap/useradd.sh -c "Alice Wang" alice                      # user private group "alice", auto-created
scripts/ldap/useradd.sh -g researchers -c "Alice Wang" alice       # primary group researchers (must already exist)
scripts/ldap/useradd.sh -g researchers -u 3050 -p alicepass -s /bin/bash alice
```

Once created, the user resolves cluster-wide (`getent passwd alice` on any
node) and can SSH into `login` with their LDAP password — a home directory
is auto-created there on first login (`pam_mkhomedir`).

### `passwd.sh [-p PASSWORD] USERNAME`
Changes an existing user's password (`replace: userPassword` via
`ldapmodify`). Errors with a clear message if `USERNAME` doesn't exist.
`-p` omitted → prompts twice interactively and checks the two entries
match, like the real `passwd`.

```bash
scripts/ldap/passwd.sh alice
scripts/ldap/passwd.sh -p newpass alice
```

### `usermod.sh USERNAME -aG GROUP` / `-rG GROUP` / `-s SHELL`
Three independent operations on an existing user (errors with a clear
message if `USERNAME` doesn't exist):
- `-aG GROUP` / `-rG GROUP` — add/remove **secondary** group membership
  (`memberUid` on the target group, which must already exist). Does not
  touch the user's primary group — recreate the user with a different
  `-g` (`useradd.sh`) for that. `-rG` is this tool's own convention, not a
  real `usermod` flag (the closest stock equivalent is
  `gpasswd -d USER GROUP`).
- `-s SHELL` — change `loginShell`. Same absolute-path requirement as
  `useradd.sh -s` (see above) — rejected up front if it isn't one.

```bash
scripts/ldap/usermod.sh alice -aG admins
scripts/ldap/usermod.sh alice -rG admins
scripts/ldap/usermod.sh alice -s /bin/bash
```

### `userdel.sh USERNAME` / `groupdel.sh GROUPNAME`
Deletes the entry. No confirmation prompt, no check for whether a group
being deleted is still someone's primary group — mirrors how the LDAP
server itself behaves (deleting a still-referenced group just leaves
dangling `gidNumber`s, same as it would with plain `ldapdelete`).

```bash
scripts/ldap/userdel.sh alice
scripts/ldap/groupdel.sh researchers
```

### `users.sh [USERNAME]` / `groups.sh [GROUPNAME]`
Query. No argument → lists everyone in the LDAP range (`3000 <= uid/gid <
60000`, i.e. excluding `testuser` and system/reserved accounts like
`nobody`). With a name → just that one entry. Thin wrappers around
`getent passwd`/`getent group` run on `controller` — same NSS path every
role container resolves against, so results can never drift from what the
cluster actually sees. A missing name behaves like `getent` itself: no
output, non-zero exit.

```bash
scripts/ldap/users.sh              # everyone
scripts/ldap/users.sh alice        # just alice
scripts/ldap/groups.sh
scripts/ldap/groups.sh researchers
```

You can also just run `getent passwd` / `getent group` / `id <user>`
directly on any role container — same idea as querying NIS or SSSD, `nslcd`
is just the backend here. These wrappers exist so you don't have to
remember the container name or the uid/gid range filter.

## Manual / advanced operations

Anything these wrappers don't cover, drive `ldapadd`/`ldapmodify`/`ldapdelete`
directly against the same schema:

```bash
docker compose exec ldap ldapadd -x -D cn=admin,dc=cluster,dc=local -w "$LDAP_ADMIN_PASSWORD" <<'EOF'
dn: uid=alice,ou=People,dc=cluster,dc=local
objectClass: inetOrgPerson
objectClass: posixAccount
objectClass: shadowAccount
uid: alice
cn: Alice Wang
sn: Wang
uidNumber: 3001
gidNumber: 3000
homeDirectory: /home/alice
loginShell: /bin/bash
userPassword: alicepass
EOF
```

Base DN is `dc=cluster,dc=local`, admin bind DN is `cn=admin,dc=cluster,dc=local` (password: `LDAP_ADMIN_PASSWORD` in `.env`), people live under `ou=People`, groups under `ou=Groups`.
