#!/bin/bash
# usermod-style secondary group membership + shell change. -aG/-rG are this
# tool's own convention (real usermod has no -rG; the closest stock
# equivalent is `gpasswd -d USER GROUP`) -- kept symmetric for convenience.
# -aG/-rG do not touch a user's primary group (see useradd.sh's -g).
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/ldap/lib.sh

usage() { echo "Usage: $0 USERNAME -aG GROUP | -rG GROUP | -s SHELL" >&2; exit 1; }
[ $# -eq 3 ] || usage
USERNAME="$1"
MODE="$2"
ARG="$3"

dn_exists "uid=$USERNAME,ou=People,$BASE_DN" || { echo "User '$USERNAME' not found -- create it first with scripts/ldap/useradd.sh" >&2; exit 1; }

case "$MODE" in
    -aG|-rG)
        dn_exists "cn=$ARG,ou=Groups,$BASE_DN" || { echo "Group '$ARG' not found -- create it first with scripts/ldap/groupadd.sh" >&2; exit 1; }
        if [ "$MODE" = "-aG" ]; then
            CHANGE=$'add: memberUid\nmemberUid: '"$USERNAME"
        else
            CHANGE=$'delete: memberUid\nmemberUid: '"$USERNAME"
        fi
        ldap_run ldapmodify <<EOF
dn: cn=$ARG,ou=Groups,$BASE_DN
changetype: modify
$CHANGE
EOF
        if [ "$MODE" = "-aG" ]; then
            echo "Added $USERNAME to $ARG"
        else
            echo "Removed $USERNAME from $ARG"
        fi
        ;;
    -s)
        require_abs_path "$ARG" "-s"
        ldap_run ldapmodify <<EOF
dn: uid=$USERNAME,ou=People,$BASE_DN
changetype: modify
replace: loginShell
loginShell: $ARG
EOF
        echo "Changed $USERNAME's shell to $ARG"
        ;;
    *) usage ;;
esac
