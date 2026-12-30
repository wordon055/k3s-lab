# k3s-lab

A three-node Kubernetes cluster on Proxmox VE, built from code: Terraform creates the VMs,
k3s runs Kubernetes, Argo CD keeps the apps in line with this repo, and Longhorn copies
their data to every node.

```mermaid
flowchart LR
  git[This repo] -->|watched by| argo[Argo CD]
  tf[Terraform] -->|Proxmox API| vms[3 VMs]
  vms --> k3s[k3s, 3 servers with etcd]
  argo --> k3s
  k3s --> lh[Longhorn, 3 copies]
  k3s --> kuma[Uptime Kuma]
  k3s --> falco[Falco, watches every node]
  falco -->|alerts| talon[Falco Talon, kills hacked test pods]
  kuma --> lh
```

| Path | What it holds |
|---|---|
| `terraform/` | The three VMs, cloned from a cloud-init template |
| `scripts/bootstrap.sh` | From new VMs to k3s + Argo CD |
| `scripts/restore-uptime-kuma.sh` | Puts the backed-up data into a new cluster |
| `docs/rebuild.md` | Delete the whole cluster and bring it back (in Thai) |
| `argocd/` | One Argo CD application per app |
| `apps/` | Kubernetes manifests |
| `certs/` | Public certificate that encrypts secrets (safe to share) |

## What was tested

- **Self-healing:** deleting the Uptime Kuma deployment by hand. Argo CD recreated it, ready in 12 seconds.
- **Node failure:** hard-stopping the VM that ran Uptime Kuma. The pod and its volume came up
  on another node by themselves, within 10 minutes, with the monitors still there.
- **Backup and restore:** `scripts/restore-test.sh` backs up Uptime Kuma to NFS and restores it
  as a separate copy. The copy came up with the same account and monitors.

## Threat detection

Falco reports suspicious behaviour in every container. Falco Talon reacts: when a pod runs a
program that was not in its image, Talon deletes that pod. Its account can only delete pods in
the `victim` namespace, so a wrong rule cannot remove a real app.

## Build it

You need a Proxmox VE 9 node, a machine with Terraform and `kubectl`, and an SSH key at `~/.ssh/id_ed25519`.

### 1. Template and API token (on the Proxmox node, once)

```bash
ST=local-lvm   # storage
BR=vmbr0       # bridge

wget -O /tmp/noble.img https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
qm create 9000 --name lab-ubuntu-2404 --ostype l26 --cores 2 --memory 2048 \
  --scsihw virtio-scsi-pci --scsi0 $ST:0,import-from=/tmp/noble.img \
  --ide2 $ST:cloudinit --boot order=scsi0 --serial0 socket --vga serial0 \
  --net0 virtio,bridge=$BR
qm template 9000

pveum pool add lab
pveum user add terraform@pve
pveum role add TerraformLab --privs "Pool.Audit,Datastore.Audit,Datastore.AllocateSpace,SDN.Audit,SDN.Use,VM.Audit,VM.Allocate,VM.Clone,VM.PowerMgmt,VM.Config.CDROM,VM.Config.CPU,VM.Config.Cloudinit,VM.Config.Disk,VM.Config.HWType,VM.Config.Memory,VM.Config.Network,VM.Config.Options"
pveum role add TemplateClone --privs "VM.Audit,VM.Clone"
for p in /pool/lab /storage/$ST /sdn/zones/localnetwork/$BR; do
  pveum acl modify $p --users terraform@pve --roles TerraformLab
done
pveum acl modify /vms/9000 --users terraform@pve --roles TemplateClone
pveum user token add terraform@pve lab --privsep 0
```

The token can change only VMs in the `lab` pool, and can clone the template but not change it.

### 2. VMs

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # then edit it
read -rsp 'token: ' PROXMOX_VE_API_TOKEN; echo  # terraform@pve!lab=<value>
export PROXMOX_VE_API_TOKEN
terraform init
terraform apply -parallelism=1
```

`-parallelism=1` avoids a "cloudinit.qcow2 already exists" error seen when cloning all three at once.

### 3. Cluster and apps

```bash
cd ..
BACKUP_TARGET=nfs://10.0.0.9:/srv/longhorn-backup scripts/bootstrap.sh 10.0.0.21 10.0.0.22 10.0.0.23
export KUBECONFIG=~/.kube/k3s-lab
```

`BACKUP_TARGET` is given here because its address does not belong in a public repo. Use `none` for no backups.

Uptime Kuma is installed last, so its data can be restored before Argo CD makes an empty disk:

```bash
scripts/restore-uptime-kuma.sh               # with the data from the newest backup
kubectl apply -f argocd/uptime-kuma.yaml     # or new and empty
```

Using a fork? Change `repoURL` in the files under `argocd/` that point to this repo first.

## Secrets

[Sealed Secrets](https://github.com/bitnami/sealed-secrets) keeps secrets in this public repo
in encrypted form. Only the private key in the cluster can open them.

```bash
scripts/seal.sh <namespace> <secret name> <key> apps/<app>/<file>.yaml   # asks for the value, then commit the file
scripts/sealed-key.sh backup    # save the private key outside the cluster
scripts/sealed-key.sh check     # prove the saved key opens every SealedSecret here
```

`scripts/bootstrap.sh` puts the saved key into a new cluster before it installs the apps.
Without that key, the encrypted files here cannot be opened and must be made again.

Using a fork? Seal your own values: replace `certs/sealed-secrets.pem` with the output of
`kubeseal --fetch-cert`.

## Limits

- All three VMs run on one Proxmox node, so losing that node takes down the lab.
- Uptime Kuma runs as a single pod, so it is down while it moves.
- `scripts/bootstrap.sh` has not yet been run from start to finish on new VMs.
- Argo CD uses its self-signed certificate.
