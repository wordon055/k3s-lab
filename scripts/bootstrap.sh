#!/usr/bin/env bash
# Turn three fresh VMs into a k3s cluster with Argo CD, then let Argo CD install the apps.
# For new VMs only.
#   BACKUP_TARGET=nfs://<server>:/<folder> scripts/bootstrap.sh <ip1> <ip2> <ip3>
#   BACKUP_TARGET=none                     scripts/bootstrap.sh ...   no backups
# The address is given here because this repo is public.
# Uptime Kuma is left out, so its data can be restored before Argo CD makes an empty disk.
set -euo pipefail

K3S_VERSION=v1.37.4+k3s1
ARGOCD_VERSION=v3.6.7
SSH_USER=ubuntu

[ $# -eq 3 ] || { echo "usage: BACKUP_TARGET=nfs://<server>:/<folder>|none $0 <ip1> <ip2> <ip3>" >&2; exit 2; }
BACKUP_TARGET=${BACKUP_TARGET:-}
if [[ $BACKUP_TARGET != none && ! $BACKUP_TARGET =~ ^nfs://[A-Za-z0-9.-]+:/[A-Za-z0-9._/-]+$ ]]; then
  echo "Set BACKUP_TARGET=nfs://<server>:/<folder>, or BACKUP_TARGET=none" >&2
  exit 2
fi
command -v kubectl >/dev/null || { echo "kubectl is not installed" >&2; exit 1; }
cd "$(dirname "$0")/.."
first=$1
exec </dev/null # or ssh would swallow the commands pasted after this one

on() { # on <ip> <command>
  local ip=$1; shift
  ssh -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=5 "$SSH_USER@$ip" "$@"
}

wait_for() { # wait_for <seconds> <what> <command...>
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@" >/dev/null 2>&1; do
    [ $SECONDS -lt $end ] || { echo "gave up waiting for: $what" >&2; return 1; }
    sleep 5
  done
}

fresh_ssh() { # a new VM on an old address has a new host key
  ssh-keygen -R "$1" >/dev/null 2>&1 || true
  on "$1" true
}

echo "== check"
for ip in "$@"; do
  wait_for 300 "SSH on $ip" fresh_ssh "$ip"
  if on "$ip" 'test -e /usr/local/bin/k3s'; then
    echo "$ip already has k3s: this script is for new VMs only" >&2
    exit 1
  fi
  on "$ip" 'cloud-init status --wait >/dev/null || true' || true
  wait_for 60 "SSH on $ip after its first boot" fresh_ssh "$ip"
done

for ip in "$@"; do
  echo "== prepare $ip"
  on "$ip" 'sudo bash -s' <<'REMOTE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq open-iscsi nfs-common >/dev/null </dev/null
systemctl enable --now iscsid
# multipathd can grab Longhorn's block devices
systemctl disable --now multipathd.socket multipathd 2>/dev/null || true
# Without this, pods inherit the host's DNS search domain. If that domain answers
# every name, "github.com" resolves to the wrong server from inside a pod.
mkdir -p /etc/rancher/k3s
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/rancher/k3s/resolv.conf
echo 'resolv-conf: /etc/rancher/k3s/resolv.conf' > /etc/rancher/k3s/config.yaml
REMOTE
done

if [ "$BACKUP_TARGET" != none ]; then
  server=${BACKUP_TARGET#nfs://}; server=${server%%:*}
  on "$first" "timeout 10 bash -c '</dev/tcp/$server/2049'" ||
    { echo "$first cannot reach the NFS server $server (port 2049)" >&2; exit 1; }
fi

echo "== k3s on $first"
on "$first" "curl -sfL https://get.k3s.io | sudo INSTALL_K3S_VERSION='$K3S_VERSION' sh -s - server --cluster-init"
token=$(on "$first" 'sudo cat /var/lib/rancher/k3s/server/token')
for ip in "$2" "$3"; do
  echo "== k3s on $ip"
  on "$ip" "curl -sfL https://get.k3s.io | sudo INSTALL_K3S_VERSION='$K3S_VERSION' K3S_TOKEN='$token' sh -s - server --server https://$first:6443"
done

echo "== kubeconfig"
export KUBECONFIG=$HOME/.kube/k3s-lab
mkdir -p "$HOME/.kube"
(umask 077; on "$first" 'sudo cat /etc/rancher/k3s/k3s.yaml' | sed "s/127.0.0.1/$first/" > "$KUBECONFIG")
three_nodes() { [ "$(kubectl get nodes -o name | wc -l)" -eq 3 ]; }
wait_for 300 "3 nodes" three_nodes
kubectl wait --for=condition=Ready node --all --timeout=300s
scripts/timing.sh mark "k3s"

echo "== Argo CD"
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD_VERSION/manifests/install.yaml" >/dev/null
kubectl wait -n argocd --for=condition=Available deploy --all --timeout=600s
kubectl patch svc argocd-server -n argocd \
  -p '{"spec":{"type":"NodePort","ports":[{"name":"https","port":443,"nodePort":30443}]}}'
scripts/timing.sh mark "Argo CD"

export SEALED_KEY=${SEALED_KEY:-$HOME/sealed-secrets-keys/k3s-lab.yaml}
if [ -s "$SEALED_KEY" ]; then
  echo "== Sealed Secrets key" # before the apps, so the controller starts with it
  scripts/sealed-key.sh restore
else
  echo "WARNING: no key at $SEALED_KEY, so SealedSecrets already in this repo will not open" >&2
fi

echo "== apps"
for app in argocd/*.yaml; do
  [ "$app" = argocd/uptime-kuma.yaml ] || kubectl apply -f "$app"
done

echo "== Longhorn"
LH=longhorn-system
wait_for 900 "Longhorn to start" kubectl get backuptargets.longhorn.io default -n $LH
three_storage_nodes() {
  [ "$(kubectl get nodes.longhorn.io -n $LH -o name | wc -l)" -eq 3 ] &&
    kubectl wait -n $LH --for=condition=Ready nodes.longhorn.io --all --timeout=5s
}
wait_for 600 "3 Longhorn nodes" three_storage_nodes
if [ "$BACKUP_TARGET" != none ]; then
  wait_for 120 "Longhorn to accept the backup target" kubectl patch backuptargets.longhorn.io default -n $LH \
    --type merge -p "{\"spec\":{\"backupTargetURL\":\"$BACKUP_TARGET\"}}"
  kubectl wait -n $LH backuptargets.longhorn.io/default --for=jsonpath='{.status.available}'=true --timeout=300s
fi
scripts/timing.sh mark "apps and Longhorn"

echo
echo "Done. Now run: export KUBECONFIG=$KUBECONFIG"
echo "Argo CD: https://$first:30443 (user admin; read the password from secret argocd-initial-admin-secret)"
echo "Uptime Kuma is not installed yet. Choose one:"
echo "  scripts/restore-uptime-kuma.sh               with the data from the newest backup"
echo "  kubectl apply -f argocd/uptime-kuma.yaml     new and empty"
