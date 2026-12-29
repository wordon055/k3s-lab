#!/usr/bin/env bash
# Turn three fresh VMs into a k3s cluster with Argo CD, then let Argo CD install the apps.
# For new VMs only. Usage: scripts/bootstrap.sh <ip1> <ip2> <ip3>
set -euo pipefail

K3S_VERSION=v1.37.4+k3s1
ARGOCD_VERSION=v3.6.7
SSH_USER=ubuntu

[ $# -eq 3 ] || { echo "usage: $0 <ip1> <ip2> <ip3>" >&2; exit 2; }
command -v kubectl >/dev/null || { echo "kubectl is not installed" >&2; exit 1; }
cd "$(dirname "$0")/.."
first=$1

on() { # on <ip> <command>
  local ip=$1; shift
  ssh -o StrictHostKeyChecking=accept-new "$SSH_USER@$ip" "$@"
}

echo "== check"
for ip in "$@"; do
  if on "$ip" 'test -e /usr/local/bin/k3s'; then
    echo "$ip already has k3s: this script is for new VMs only" >&2
    exit 1
  fi
done

for ip in "$@"; do
  echo "== prepare $ip"
  on "$ip" 'sudo bash -s' <<'REMOTE'
set -euo pipefail
cloud-init status --wait >/dev/null || true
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
kubectl wait --for=condition=Ready node --all --timeout=300s

echo "== Argo CD"
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD_VERSION/manifests/install.yaml" >/dev/null
kubectl wait -n argocd --for=condition=Available deploy --all --timeout=600s
kubectl patch svc argocd-server -n argocd \
  -p '{"spec":{"type":"NodePort","ports":[{"name":"https","port":443,"nodePort":30443}]}}'

export SEALED_KEY=${SEALED_KEY:-$HOME/sealed-secrets-keys/k3s-lab.yaml}
if [ -s "$SEALED_KEY" ]; then
  echo "== Sealed Secrets key" # before the apps, so the controller starts with it
  scripts/sealed-key.sh restore
else
  echo "WARNING: no key at $SEALED_KEY, so SealedSecrets already in this repo will not open" >&2
fi

echo "== apps"
kubectl apply -f argocd/

echo
echo "Done. export KUBECONFIG=$KUBECONFIG"
echo "Argo CD: https://$first:30443 (user admin; read the password from secret argocd-initial-admin-secret)"
