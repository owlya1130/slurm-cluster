#!/bin/bash
# Lists LDAP-managed users (uid >= 3000, < 60000) as seen through NSS on
# `controller` -- the same `getent passwd` every role container resolves
# against, so this never drifts from what the cluster actually sees.
# Usage: users.sh [USERNAME]  -- omit to list everyone.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [ $# -eq 1 ]; then
    docker compose exec -T controller getent passwd "$1"
else
    docker compose exec -T controller getent passwd | awk -F: '$3+0>=3000 && $3+0<60000'
fi
