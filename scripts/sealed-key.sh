#!/usr/bin/env bash
# Keep the Sealed Secrets private key outside the cluster. Without it, a new
# cluster cannot open any SealedSecret in this repo. NEVER commit the key file.
#   scripts/sealed-key.sh backup     save the key(s) to $SEALED_KEY
#   scripts/sealed-key.sh check      prove the saved key opens every SealedSecret here
#   scripts/sealed-key.sh restore    put the saved key into the current cluster
set -euo pipefail

SEALED_KEY=${SEALED_KEY:-$HOME/sealed-secrets-keys/k3s-lab.yaml}
LABEL=sealedsecrets.bitnami.com/sealed-secrets-key
cd "$(dirname "$0")/.."

need_file() { [ -s "$SEALED_KEY" ] || { echo "no key file at $SEALED_KEY" >&2; exit 1; }; }

case "${1:-}" in
  backup)
    umask 077
    mkdir -p "$(dirname "$SEALED_KEY")"
    kubectl get secret -n kube-system -l "$LABEL" -o yaml > "$SEALED_KEY.new"
    if ! grep -q 'tls.key:' "$SEALED_KEY.new"; then
      rm -f "$SEALED_KEY.new"
      echo "the cluster has no sealing key yet, nothing saved" >&2
      exit 1
    fi
    if [ -e "$SEALED_KEY" ]; then mv "$SEALED_KEY" "$SEALED_KEY.$(date +%Y%m%d-%H%M%S)"; fi
    mv "$SEALED_KEY.new" "$SEALED_KEY"
    echo "Saved $(grep -c 'tls.key:' "$SEALED_KEY") key(s) to $SEALED_KEY"
    ;;
  check)
    need_file
    files=$(grep -rl '^kind: SealedSecret$' apps || true)
    [ -n "$files" ] || { echo "no SealedSecret files in apps/ to check" >&2; exit 1; }
    bad=0
    while IFS= read -r f; do
      if kubeseal --recovery-unseal --recovery-private-key "$SEALED_KEY" < "$f" >/dev/null 2>&1; then
        echo "ok    $f"
      else
        echo "FAIL  $f"; bad=1
      fi
    done <<< "$files"
    exit "$bad"
    ;;
  restore)
    need_file
    kubectl apply -f "$SEALED_KEY"
    # a controller that is already running reads keys only when it starts
    kubectl delete pod -n kube-system -l name=sealed-secrets-controller --ignore-not-found
    ;;
  *)
    echo "usage: $0 backup|check|restore" >&2; exit 2 ;;
esac
