#!/bin/bash
# useradd-style convenience wrapper around ldapadd -- see CLAUDE.md's
# "LDAP identity server & clients" section.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/ldap/lib.sh

usage() { echo "Usage: $0 [-g GROUP] [-u UID] [-c \"Full Name\"] [-p PASSWORD] [-s SHELL] USERNAME" >&2; exit 1; }

UID_NUM=""
GROUP=""
GROUP_EXPLICIT=""
COMMENT=""
PASSWORD=""
SHELL_PATH="/bin/bash"
while getopts "u:g:c:p:s:" opt; do
    case "$opt" in
        u) UID_NUM="$OPTARG" ;;
        g) GROUP="$OPTARG"; GROUP_EXPLICIT=1 ;;
        c) COMMENT="$OPTARG" ;;
        p) PASSWORD="$OPTARG" ;;
        s) SHELL_PATH="$OPTARG" ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 1 ] || usage
USERNAME="$1"
# -g omitted -> user private group, same convention as useradd on
# Fedora/RHEL/Rocky (USERGROUPS_ENAB yes in /etc/login.defs): a group named
# after the user, created here if it doesn't exist yet. -g given but
# pointing at a nonexistent group is still an error below, not
# auto-created -- an explicit -g is assumed to be a real typo if it
# doesn't resolve, not an implicit "create this for me".
[ -n "$GROUP" ] || GROUP="$USERNAME"

require_abs_path "$SHELL_PATH" "-s"

ensure_base_ous

# ldapsearch exits non-zero ("no such object") when the group doesn't
# exist -- under set -e/pipefail that would otherwise abort the script
# before the "not found"/auto-create logic below ever runs, so it must be
# swallowed.
GID=$(ldap_run ldapsearch -LLL -b "cn=$GROUP,ou=Groups,$BASE_DN" gidNumber 2>/dev/null \
    | awk -F': ' '$1=="gidNumber" {print $2}') || true
if [ -z "$GID" ]; then
    if [ -n "$GROUP_EXPLICIT" ]; then
        echo "Group '$GROUP' not found -- create it first with scripts/ldap/groupadd.sh" >&2
        exit 1
    fi
    GID=$(next_id gidNumber ou=Groups)
    ldap_run ldapadd <<EOF
dn: cn=$GROUP,ou=Groups,$BASE_DN
objectClass: posixGroup
cn: $GROUP
gidNumber: $GID
EOF
    echo "Created user private group $GROUP (gid=$GID)"
fi

[ -n "$UID_NUM" ] || UID_NUM=$(next_id uidNumber ou=People)

CN="${COMMENT:-$USERNAME}"
SN="${CN##* }"

if [ -z "$PASSWORD" ]; then
    # IFS= : plain `read -r VAR` still strips leading/trailing whitespace
    # from the input even for a single variable (that's IFS word-splitting,
    # not something -r disables) -- clearing IFS for this read is what
    # actually preserves a password with leading/trailing spaces verbatim.
    IFS= read -r -s -p "Password for $USERNAME: " PASSWORD
    echo
fi

ldap_run ldapadd <<EOF
dn: uid=$USERNAME,ou=People,$BASE_DN
objectClass: inetOrgPerson
objectClass: posixAccount
objectClass: shadowAccount
uid: $USERNAME
cn: $CN
sn: $SN
uidNumber: $UID_NUM
gidNumber: $GID
homeDirectory: /home/$USERNAME
loginShell: $SHELL_PATH
userPassword: $PASSWORD
EOF

echo "Created user $USERNAME (uid=$UID_NUM, gid=$GID)"
