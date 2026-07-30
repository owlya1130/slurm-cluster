#!/bin/bash
# passwd-style password change wrapper around ldapmodify.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/ldap/lib.sh

usage() { echo "Usage: $0 [-p PASSWORD] USERNAME" >&2; exit 1; }

PASSWORD=""
while getopts "p:" opt; do
    case "$opt" in
        p) PASSWORD="$OPTARG" ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 1 ] || usage
USERNAME="$1"

dn_exists "uid=$USERNAME,ou=People,$BASE_DN" || { echo "User '$USERNAME' not found -- create it first with scripts/ldap/useradd.sh" >&2; exit 1; }

if [ -z "$PASSWORD" ]; then
    # IFS= : plain `read -r VAR` still strips leading/trailing whitespace
    # from the input even for a single variable (that's IFS word-splitting,
    # not something -r disables) -- clearing IFS for this read is what
    # actually preserves a password with leading/trailing spaces verbatim.
    IFS= read -r -s -p "New password for $USERNAME: " PASSWORD
    echo
    IFS= read -r -s -p "Retype new password: " PASSWORD2
    echo
    [ "$PASSWORD" = "$PASSWORD2" ] || { echo "Passwords do not match" >&2; exit 1; }
fi

ldap_run ldapmodify <<EOF
dn: uid=$USERNAME,ou=People,$BASE_DN
changetype: modify
replace: userPassword
userPassword: $PASSWORD
EOF

echo "Password updated for $USERNAME"
