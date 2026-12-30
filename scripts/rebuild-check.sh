#!/usr/bin/env bash
# Checks for docs/rebuild.md. "before" only reads: it deletes nothing.
#   scripts/rebuild-check.sh before <folder with terraform.tfstate>
#   scripts/rebuild-check.sh after
set -uo pipefail

VMS="k3s-1 k3s-2 k3s-3"
WORK=$HOME/rebuild-lab
SEALED_KEY=${SEALED_KEY:-$HOME/sealed-secrets-keys/k3s-lab.yaml}
mode=${1:-} tfdir=${2:-}
if [ "$mode" = before ] && [ -n "$tfdir" ]; then
  tfdir=$(cd "$tfdir" && pwd) || exit 2
elif [ "$mode" != after ]; then
  echo "usage: $0 before <folder with terraform.tfstate> | after" >&2; exit 2
fi
cd "$(dirname "$0")/.." || exit 2
umask 077
mkdir -p "$WORK"

bad=0
ok()   { echo "ok    $*"; }
fail() { echo "FAIL  $*"; bad=1; }
hello_hash() { # never prints the secret itself
  local v
  v=$(kubectl get secret hello -n sealed-demo -o jsonpath='{.data.message}' 2>/dev/null)
  [ -n "$v" ] && printf %s "$v" | sha256sum | cut -d' ' -f1
}
nodes_ready() {
  [ "$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" {print $1}' | sort | xargs)" = "$VMS" ]
}
apps_bad() { # every app in argocd/ that is not Synced and Healthy
  local f name st
  for f in argocd/*.yaml; do
    name=$(basename "$f" .yaml)
    st=$(kubectl get applications.argoproj.io "$name" -n argocd \
      -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
    [ "$st" = Synced/Healthy ] || echo "$name=${st:-missing}"
  done
}

if [ "$mode" = before ]; then
  echo "== repo"
  if git fetch -q origin && [ -z "$(git status --porcelain)" ] &&
     [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ]; then
    ok "this copy is the same as GitHub"
  else
    fail "this copy differs from GitHub (git status; git pull)"
  fi

  echo "== cluster"
  if nodes_ready; then ok "nodes Ready: $VMS"; else fail "not exactly $VMS Ready"; fi
  b=$(apps_bad)
  if [ -z "$b" ]; then ok "all Argo CD apps Synced/Healthy"; else fail "apps: $(xargs <<< "$b")"; fi
  h=$(hello_hash)
  if [ -n "$h" ]; then
    echo "$h" > "$WORK/hello.sha256"; ok "fingerprint of secret hello saved"
  else
    fail "secret hello not found in sealed-demo"
  fi

  echo "== backup"
  auto=$(kubectl get backups.longhorn.io -n longhorn-system -o json 2>/dev/null | python3 -c '
import datetime, json, sys
best = None
for b in json.load(sys.stdin)["items"]:
    s = b.get("status") or {}
    l = s.get("labels") or {}
    k = json.loads(l.get("KubernetesStatus") or "{}")
    if s.get("state") == "Completed" and l.get("RecurringJob") == "daily-backup" and k.get("pvcName") == "uptime-kuma-longhorn" and k.get("namespace") == "uptime-kuma":
        best = max(best or ("",), (s["snapshotCreatedAt"], b["metadata"]["name"]))
if best:
    t = datetime.datetime.fromisoformat(best[0].replace("Z", "+00:00"))
    age = (datetime.datetime.now(datetime.timezone.utc) - t).total_seconds() / 3600
    print(best[1], best[0], round(age, 1), "new" if age < 26 else "old")
' 2>/dev/null)
  read -r name taken age fresh <<< "$auto"
  if [ "${fresh:-}" = new ]; then
    ok "nightly backup $name Completed ($taken, $age hours ago)"
  else
    fail "no nightly backup of Uptime Kuma in the last 26 hours ${name:+(newest: $name, $taken)}"
  fi
  url=$(kubectl get backuptargets.longhorn.io default -n longhorn-system -o jsonpath='{.spec.backupTargetURL}' 2>/dev/null)
  dir=${url#nfs://*:}
  if [ -n "$name" ] && [ -n "$(find "$dir" -name "backup_$name.cfg" -size +0 2>/dev/null)" ]; then
    ok "its files are on this machine, outside the cluster"
  else
    fail "backup files of ${name:-the nightly backup} not found under ${dir:-the backup folder} on this machine"
  fi

  echo "== Sealed Secrets key"
  if SEALED_KEY=$SEALED_KEY scripts/sealed-key.sh check >/dev/null 2>&1; then
    ok "the saved key opens every SealedSecret"
  else
    fail "scripts/sealed-key.sh check"
  fi

  echo "== Terraform"
  if cmp -s terraform/main.tf "$tfdir/main.tf"; then
    ok "main.tf is the same as in this repo"
  else
    fail "$tfdir/main.tf differs from terraform/main.tf"
  fi
  state=$(terraform -chdir="$tfdir" state list 2>/dev/null | sort | xargs)
  if [ "$state" = "$(for v in $VMS; do printf 'proxmox_virtual_environment_vm.k3s["%s"]\n' "$v"; done | xargs)" ]; then
    ok "the state holds only $VMS"
  else
    fail "the state in $tfdir is not exactly $VMS"
  fi
  if [ -z "${PROXMOX_VE_API_TOKEN:-}" ]; then
    fail "PROXMOX_VE_API_TOKEN is not set, so the destroy plan was not checked"
  else
    plan=$(mktemp)
    if terraform -chdir="$tfdir" plan -destroy -input=false -out="$plan" >/dev/null 2>"$plan.err" &&
       vms=$(terraform -chdir="$tfdir" show -json "$plan" | python3 -c '
import json, sys
want = set(sys.argv[1].split())
changes = [c for c in json.load(sys.stdin).get("resource_changes", []) if c["change"]["actions"] != ["no-op"]]
got = {c["change"]["before"]["name"]: c["change"]["before"] for c in changes}
if len(changes) != 3 or set(got) != want or any(
        c["change"]["actions"] != ["delete"] or c["type"] != "proxmox_virtual_environment_vm" for c in changes):
    sys.exit(1)
print(", ".join("{} (VM {})".format(n, got[n]["vm_id"]) for n in sorted(got)))
' "$VMS"); then
      ok "destroy plan: 3 to destroy, only $vms"
    else
      fail "the destroy plan is not exactly $VMS. Run it by hand and read it."
      cat "$plan.err" 2>/dev/null
    fi
    rm -f "$plan" "$plan.err"
  fi

  echo
  if [ $bad = 0 ]; then
    echo "All automatic checks passed. Still by hand: open a restored copy, and copy the backups off this machine."
  else
    echo "STOP: do not destroy anything until every line says ok."
  fi
  exit $bad
fi

echo "== wait for nodes and apps (up to 15 minutes)"
end=$((SECONDS + 900))
until nodes_ready && [ -z "$(apps_bad)" ]; do
  [ $SECONDS -lt $end ] || break
  sleep 10
done
if nodes_ready; then ok "nodes Ready: $VMS"; else fail "not exactly $VMS Ready"; fi
b=$(apps_bad)
if [ -z "$b" ]; then ok "all Argo CD apps Synced/Healthy"; else fail "apps: $(xargs <<< "$b")"; fi

echo "== Uptime Kuma"
vol=$(kubectl get pvc uptime-kuma-longhorn -n uptime-kuma -o jsonpath='{.spec.volumeName}' 2>/dev/null)
from=$(kubectl get volumes.longhorn.io "$vol" -n longhorn-system -o jsonpath='{.spec.fromBackup}' 2>/dev/null)
if [ -n "$vol" ] && [ -n "$from" ]; then ok "its disk came from a backup"; else fail "its disk did not come from a backup"; fi

echo "== Sealed Secrets"
if [ -s "$WORK/hello.sha256" ] && [ "$(hello_hash)" = "$(cat "$WORK/hello.sha256")" ]; then
  ok "secret hello has the same value as before"
else
  fail "secret hello is missing or different"
fi

echo "== Falco and Talon"
T=rebuild-test
killed=no
if kubectl create deployment $T -n victim --image=ubuntu:24.04 -- sleep 3600 >/dev/null &&
   kubectl rollout status deploy/$T -n victim --timeout=180s >/dev/null; then
  for _ in 1 2 3; do
    pod=$(kubectl get pods -n victim -l app=$T --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    [ -n "$pod" ] || { sleep 10; continue; }
    kubectl exec -n victim "$pod" -- sh -c 'cp /bin/ls /tmp/evil && /tmp/evil' >/dev/null 2>&1
    if kubectl wait -n victim --for=delete "pod/$pod" --timeout=45s >/dev/null 2>&1; then killed=yes; break; fi
  done
fi
kubectl delete deployment $T -n victim --ignore-not-found >/dev/null
if [ $killed = yes ]; then ok "Talon deleted the hacked test pod"; else fail "the hacked test pod was not deleted"; fi

[ $bad = 0 ] && scripts/timing.sh mark "checks"
echo
if [ $bad = 0 ]; then
  echo "All automatic checks passed. Still by hand: log in to Uptime Kuma and compare the monitors."
else
  echo "Some checks failed."
fi
exit $bad
