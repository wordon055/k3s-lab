#!/usr/bin/env bash
# Encrypt one value into a SealedSecret file that is safe to commit.
# Needs kubeseal and certs/sealed-secrets.pem, but no access to the cluster.
#   scripts/seal.sh <namespace> <secret name> <key> <output file>
set -euo pipefail

[ $# -eq 4 ] || { echo "usage: $0 <namespace> <secret name> <key> <output file>" >&2; exit 2; }
ns=$1 name=$2 key=$3 out=$4
cert=$(cd "$(dirname "$0")/.." && pwd)/certs/sealed-secrets.pem
command -v kubeseal >/dev/null || { echo "kubeseal is not installed" >&2; exit 1; }
[ -s "$cert" ] || { echo "missing $cert" >&2; exit 1; }

read -rsp "Value for $key (not shown): " value; echo >&2
[ -n "$value" ] || { echo "empty value, nothing written" >&2; exit 1; }
sealed=$(printf %s "$value" | kubeseal --raw --cert "$cert" --namespace "$ns" --name "$name" --from-file=/dev/stdin)

mkdir -p "$(dirname "$out")"
cat > "$out" <<YAML
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: $name
  namespace: $ns
spec:
  encryptedData:
    $key: $sealed
YAML
echo "Wrote $out"
