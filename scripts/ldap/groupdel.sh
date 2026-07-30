#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/ldap/lib.sh

[ $# -eq 1 ] || { echo "Usage: $0 GROUPNAME" >&2; exit 1; }
ldap_run ldapdelete "cn=$1,ou=Groups,$BASE_DN"
echo "Deleted group $1"
