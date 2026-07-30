#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/ldap/lib.sh

[ $# -eq 1 ] || { echo "Usage: $0 USERNAME" >&2; exit 1; }
USERNAME="$1"
case "$USERNAME" in
    */*|.|..) echo "Refusing to delete: invalid username '$USERNAME'" >&2; exit 1 ;;
esac

ldap_run ldapdelete "uid=$USERNAME,ou=People,$BASE_DN"

# Also remove the home directory on the shared /home volume. Real userdel
# defaults to *leaving* it (only -r removes it) -- deliberately different
# here: this cluster's uid/gid auto-assignment (lib.sh's next_id) reuses
# freed-up numbers from deleted accounts, so a stale leftover directory can
# silently end up owned by a later-created, unrelated user sharing that
# recycled uid, breaking their login ("su: Permission denied") until
# someone notices. Removing it here is what actually prevents that.
docker compose exec -T controller rm -rf "/home/$USERNAME"

echo "Deleted user $USERNAME (including /home/$USERNAME)"
