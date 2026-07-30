#!/bin/bash
# Lists LDAP-managed groups (gid >= 3000, < 60000) as seen through NSS on
# `controller` -- see users.sh.
# Usage: groups.sh [GROUPNAME]  -- omit to list everyone.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [ $# -eq 1 ]; then
    docker compose exec -T controller getent group "$1"
else
    docker compose exec -T controller getent group | awk -F: '$3+0>=3000 && $3+0<60000'
fi
