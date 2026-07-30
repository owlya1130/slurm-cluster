# Shared helpers for the other scripts in this directory. Sourced, not run
# directly -- callers must `cd` to the repo root first (see any of the
# other scripts here) so `.env` and `docker compose` resolve correctly,
# same convention as scripts/smoke-test.sh.

BASE_DN="dc=cluster,dc=local"
LDAP_ADMIN_PW="${LDAP_ADMIN_PASSWORD:-$(grep -E '^LDAP_ADMIN_PASSWORD=' .env 2>/dev/null | cut -d= -f2)}"

# Runs an ldap* client tool (ldapadd/ldapmodify/ldapdelete/ldapsearch) inside
# the `ldap` container, bound as admin. Extra args go after the bind flags,
# so callers can pass ldapsearch's base/filter/attrs etc. positionally.
ldap_run() {
    local cmd="$1"; shift
    docker compose exec -T ldap "$cmd" -x -D "cn=admin,$BASE_DN" -w "$LDAP_ADMIN_PW" "$@"
}

# Creates ou=People/ou=Groups if they don't exist yet (first use against a
# freshly-started `ldap` service). ldapadd on an existing entry just fails
# with "Already exists", which is harmless here.
ensure_base_ous() {
    ldap_run ldapadd >/dev/null 2>&1 <<EOF || true
dn: ou=People,$BASE_DN
objectClass: organizationalUnit
ou: People

dn: ou=Groups,$BASE_DN
objectClass: organizationalUnit
ou: Groups
EOF
}

# next_id <uidNumber|gidNumber> <ou=People|ou=Groups> -- largest existing
# value under that OU, +1; 3000 if none exist yet (keeps clear of the
# image's built-in testuser at uid 2000 and system accounts).
next_id() {
    local attr="$1" ou="$2" max
    # ldapsearch exits non-zero if $ou doesn't exist at all (as opposed to
    # existing with zero matches, which is a normal success) -- callers are
    # expected to ensure_base_ous first, but under set -e/pipefail a stale
    # assumption there would silently abort the whole calling script instead
    # of falling through to the "no entries yet" default below, so swallow it.
    max=$(ldap_run ldapsearch -LLL -b "$ou,$BASE_DN" "($attr=*)" "$attr" 2>/dev/null \
        | awk -F': ' -v a="$attr" '$1==a {print $2}' | sort -n | tail -1) || true
    echo "$((${max:-2999} + 1))"
}

# dn_exists <dn> -- true (exit 0) if that DN exists, false otherwise. Same
# set -e/pipefail swallowing as next_id -- ldapsearch's own "no such object"
# exit code is exactly the "does it exist" answer we're computing, not an
# error to propagate.
dn_exists() {
    local dn="$1" count
    count=$(ldap_run ldapsearch -LLL -b "$dn" -s base dn 2>/dev/null | grep -c '^dn:') || true
    [ "$count" = "1" ]
}

# require_abs_path <value> <flag> -- exits with a clear error unless $value
# looks like an absolute path. For catching e.g. `-s bash` (a bare command
# name) before it's written to LDAP as loginShell: sshd/su exec the
# passwd-db shell path directly rather than searching $PATH for it, so a
# non-absolute value silently breaks every future login as that user until
# someone notices and fixes it by hand.
require_abs_path() {
    local value="$1" flag="$2"
    case "$value" in
        /*) ;;
        *) echo "$flag expects an absolute path (e.g. /bin/bash), got: $value" >&2; exit 1 ;;
    esac
}
