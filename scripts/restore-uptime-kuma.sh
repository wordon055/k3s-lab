#!/usr/bin/env bash
# Put the backed-up Uptime Kuma data into a NEW cluster, then let Argo CD install the app.
# Run it after scripts/bootstrap.sh. It never overwrites: it stops if the disk already exists.
#   scripts/restore-uptime-kuma.sh                 newest backup
#   scripts/restore-uptime-kuma.sh <backup name>   that backup
set -euo pipefail

NS=uptime-kuma
PVC=uptime-kuma-longhorn
LH=longhorn-system
want=${1:-}
[ $# -le 1 ] || { echo "usage: $0 [backup name]" >&2; exit 2; }
cd "$(dirname "$0")/.."

die() { echo "$*" >&2; exit 1; }

echo "== check"
kubectl get namespace "$LH" >/dev/null || die "Cannot reach the cluster, or Longhorn is not installed. Is KUBECONFIG set?"
[ -z "$(kubectl get pvc "$PVC" -n "$NS" --ignore-not-found -o name)" ] ||
  die "PVC $NS/$PVC already exists. Nothing was changed."
[ -z "$(kubectl get applications.argoproj.io uptime-kuma -n argocd --ignore-not-found -o name)" ] ||
  die "Argo CD already manages uptime-kuma, so it would create an empty disk. Nothing was changed."
[ "$(kubectl get backuptargets.longhorn.io default -n "$LH" -o jsonpath='{.status.available}')" = true ] ||
  die "The Longhorn backup target is not available."

# A new cluster reads the list of backups bit by bit. Choose only when each volume's
# latest backup has been read, or an older one could be taken by mistake.
PICK='
import json, sys
ns, pvc, want = sys.argv[1:]
items = json.load(sys.stdin)["items"]
done = {i["metadata"]["name"]: i["status"] for i in items if i["kind"] == "Backup"
        and (i.get("status") or {}).get("state") == "Completed" and i["status"].get("url")}
latest = [(i.get("status") or {}).get("lastBackupName") for i in items if i["kind"] == "BackupVolume"]
if want not in done and (not latest or not all(n in done for n in latest)):
    sys.exit(1)  # still reading
def owner(s):
    k = json.loads((s.get("labels") or {}).get("KubernetesStatus") or "{}")
    return k.get("namespace"), k.get("pvcName")
mine = {n: s for n, s in done.items() if owner(s) == (ns, pvc) and want in ("", n)}
if not mine:
    print("none")
    sys.exit()
name, s = max(mine.items(), key=lambda x: x[1]["snapshotCreatedAt"])
print(name, s["snapshotCreatedAt"], s["volumeName"], s["volumeSize"], s["url"])
'
pick() {
  kubectl get backupvolumes.longhorn.io,backups.longhorn.io -n "$LH" -o json |
    python3 -c "$PICK" "$NS" "$PVC" "$want"
}

echo "== find the backup"
end=$((SECONDS + 600))
until found=$(pick); do
  [ $SECONDS -lt $end ] || die "Longhorn did not finish reading the backups within 10 minutes."
  sleep 5
done
[ "$found" != none ] || die "No finished backup of $NS/$PVC${want:+ named $want} was found."
read -r backup taken volume size url <<< "$found"
echo "Using $backup, taken $taken"
[ -z "$(kubectl get volumes.longhorn.io "$volume" -n "$LH" --ignore-not-found -o name)" ] ||
  die "Longhorn volume $volume already exists. Nothing was changed."

echo "== restore the volume"
# Same volume name as before, so the nightly job continues the same backup history.
kubectl create -f - <<YAML
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: $volume
  namespace: $LH
spec:
  size: "$size"
  fromBackup: "$url"
  numberOfReplicas: 3
  accessMode: rwo
  frontend: blockdev
  dataEngine: v1
YAML
end=$((SECONDS + 1200))
while :; do
  state=$(kubectl get volumes.longhorn.io "$volume" -n "$LH" \
    -o jsonpath='{.status.restoreInitiated}/{.status.restoreRequired}/{.status.state}')
  [ "$state" != true/false/detached ] || break
  [ $SECONDS -lt $end ] || die "The restore did not finish within 20 minutes (started/still needed/state: $state)."
  sleep 5
done

echo "== connect it to Uptime Kuma"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl create -f - <<YAML
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $volume
spec:
  capacity:
    storage: "$size"
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: longhorn
  claimRef:
    namespace: $NS
    name: $PVC
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: $volume
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $PVC
  namespace: $NS
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: longhorn
  volumeName: $volume
  resources:
    requests:
      storage: 2Gi
YAML
kubectl wait -n "$NS" "pvc/$PVC" --for=jsonpath='{.status.phase}'=Bound --timeout=120s

echo "== start the app"
kubectl apply -f argocd/uptime-kuma.yaml
kubectl wait -n "$NS" --for=create deploy/uptime-kuma --timeout=300s
kubectl rollout status deploy/uptime-kuma -n "$NS" --timeout=600s
scripts/timing.sh mark "restore Uptime Kuma"
echo
echo "Done. Open port 30301 of any node, log in with the old account and check the monitors."
