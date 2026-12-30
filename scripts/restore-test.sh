#!/usr/bin/env bash
# Restore a backup of Uptime Kuma into a separate copy, to prove that the backup works.
# The running Uptime Kuma is not touched.
#   scripts/restore-test.sh                  back up now and start the copy on port 30302
#   scripts/restore-test.sh <backup name>    use a backup that already exists
#   scripts/restore-test.sh clean            remove the copy (the backup stays)
set -euo pipefail

NS=restore-test
SC=longhorn-restore-test

if [ "${1:-}" = clean ]; then
  kubectl delete namespace "$NS" --ignore-not-found
  kubectl delete storageclass "$SC" --ignore-not-found
  exit
fi
[ $# -le 1 ] || { echo "usage: $0 [backup name | clean]" >&2; exit 2; }

if kubectl get namespace "$NS" >/dev/null 2>&1; then
  echo "A copy is already there. Run: $0 clean" >&2
  exit 1
fi
ok=$(kubectl get backuptargets.longhorn.io default -n longhorn-system -o jsonpath='{.status.available}')
[ "$ok" = true ] || { echo "The Longhorn backup target is not available" >&2; exit 1; }

image=$(kubectl get deploy uptime-kuma -n uptime-kuma -o jsonpath='{.spec.template.spec.containers[0].image}')
name=${1:-}
if [ -z "$name" ]; then
  name=manual-$(date +%Y%m%d-%H%M%S)
  volume=$(kubectl get pvc uptime-kuma-longhorn -n uptime-kuma -o jsonpath='{.spec.volumeName}')

  echo "== snapshot $name"
  kubectl apply -f - <<YAML
apiVersion: longhorn.io/v1beta2
kind: Snapshot
metadata:
  name: $name
  namespace: longhorn-system
spec:
  volume: $volume
  createSnapshot: true
YAML
  kubectl wait -n longhorn-system "snapshots.longhorn.io/$name" --for=jsonpath='{.status.readyToUse}'=true --timeout=120s

  echo "== backup"
  kubectl apply -f - <<YAML
apiVersion: longhorn.io/v1beta2
kind: Backup
metadata:
  name: $name
  namespace: longhorn-system
spec:
  snapshotName: $name
  backupMode: incremental
  labels:
    made-by: restore-test
YAML
  kubectl wait -n longhorn-system "backups.longhorn.io/$name" --for=jsonpath='{.status.state}'=Completed --timeout=600s
fi
url=$(kubectl get -n longhorn-system "backups.longhorn.io/$name" -o jsonpath='{.status.url}')
size=$(kubectl get -n longhorn-system "backups.longhorn.io/$name" -o jsonpath='{.status.volumeSize}')

[ -n "$url" ] || { echo "Backup $name is not finished" >&2; exit 1; }

echo "== restore $name into namespace $NS"
kubectl create namespace "$NS"
kubectl apply -f - <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: $SC
provisioner: driver.longhorn.io
reclaimPolicy: Delete
parameters:
  numberOfReplicas: "1"
  fsType: ext4
  fromBackup: "$url"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data
  namespace: $NS
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $SC
  resources:
    requests:
      storage: "$size"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: uptime-kuma
  namespace: $NS
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: uptime-kuma
  template:
    metadata:
      labels:
        app: uptime-kuma
    spec:
      containers:
        - name: uptime-kuma
          image: $image
          readinessProbe:
            tcpSocket:
              port: 3001
          volumeMounts:
            - name: data
              mountPath: /app/data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: data
---
apiVersion: v1
kind: Service
metadata:
  name: uptime-kuma
  namespace: $NS
spec:
  type: NodePort
  selector:
    app: uptime-kuma
  ports:
    - port: 3001
      nodePort: 30302
YAML
kubectl rollout status deploy/uptime-kuma -n "$NS" --timeout=600s
echo
echo "The restored copy is on port 30302 of any node. Log in with the same account and check the monitors."
echo "When done: $0 clean"
