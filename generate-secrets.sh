#!/bin/bash
# Generates the munge key and JWT signing key shared by the cluster.
# Re-run only if you want to rotate the keys (all containers must be
# rebuilt/restarted afterwards since they copy the key in at startup).
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p secrets

if [ ! -f secrets/munge.key ]; then
    dd if=/dev/urandom of=secrets/munge.key bs=1 count=1024 2>/dev/null
    echo "Generated secrets/munge.key"
fi

if [ ! -f secrets/jwt_hs256.key ]; then
    dd if=/dev/urandom of=secrets/jwt_hs256.key bs=32 count=1 2>/dev/null
    echo "Generated secrets/jwt_hs256.key"
fi

chmod 0600 secrets/munge.key secrets/jwt_hs256.key
