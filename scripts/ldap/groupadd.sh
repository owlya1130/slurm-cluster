#!/bin/bash
# useradd/groupadd-style convenience wrapper around ldapadd -- see
# CLAUDE.md's "LDAP identity server & clients" section.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/ldap/lib.sh

usage() { echo "Usage: $0 [-g GID] GROUPNAME" >&2; exit 1; }

GID=""
while getopts "g:" opt; do
    case "$opt" in
        g) GID="$OPTARG" ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 1 ] || usage
GROUPNAME="$1"

ensure_base_ous
[ -n "$GID" ] || GID=$(next_id gidNumber ou=Groups)

ldap_run ldapadd <<EOF
dn: cn=$GROUPNAME,ou=Groups,$BASE_DN
objectClass: posixGroup
cn: $GROUPNAME
gidNumber: $GID
EOF

echo "Created group $GROUPNAME (gid=$GID)"
