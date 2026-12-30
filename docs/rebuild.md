# ลบ cluster ทั้งหมด แล้วกู้กลับจาก git + backup

ทำทีละข้อ ถ้าข้อไหนไม่ตรงตามที่เขียน **ให้หยุด** ทุกคำสั่งรันบน **VM Terraform** ยกเว้นข้อที่เขียนไว้เป็นอย่างอื่น

ห้ามทำตลอดขั้นตอนนี้

- ห้ามลบ `backup` หรือ `backupvolume` ของ Longhorn เพราะไฟล์จริงบน NFS จะหายด้วย
- ห้ามลบ VM ในหน้าเว็บ Proxmox ให้ Terraform ลบเอง
- ห้ามแปะเนื้อหาของไฟล์กุญแจ, tfstate, kubeconfig หรือ token ที่ไหน

## 1. เช็กก่อนลบ (ยังไม่ลบอะไร)

**1.1 หาโฟลเดอร์ที่มี tfstate ตัวจริง**

```bash
find / -name terraform.tfstate -size +200c -not -path '/proc/*' -printf '%TF %TR %s bytes  %h\n' 2>/dev/null
```

**1.2 เตรียมค่า** แก้ `TF` เป็นโฟลเดอร์จากข้อ 1.1

เปิด tmux ก่อน ถ้า SSH หลุด งานจะไม่หยุด กลับเข้ามาด้วย `tmux attach -t rebuild`

```bash
tmux new -s rebuild
```

```bash
cd ~/k3s-lab-repo && git pull
export TF=~/k3s-lab
```

รันบรรทัดนี้**แยกต่างหาก** แล้ววาง token ทั้งก้อน (`terraform@pve!lab=...`) จอจะไม่แสดง

```bash
read -rsp 'token: ' PROXMOX_VE_API_TOKEN; echo
```

```bash
export PROXMOX_VE_API_TOKEN
```

**1.3 เช็กอัตโนมัติ**

```bash
scripts/rebuild-check.sh before "$TF"
```

ทุกบรรทัดต้องขึ้น `ok` เลข VM 3 ตัวที่แสดงต้องตรงกับ `qm list | grep k3s-` บน host

**1.4 ลองกู้ backup อัตโนมัติเป็นตัวสำเนา** ใช้ชื่อ backup จากข้อ 1.3

```bash
scripts/restore-test.sh <ชื่อ backup>
```

เปิด port `30302` login ด้วยบัญชีเดิม แล้วจดจำนวน monitor ไว้เทียบทีหลัง จากนั้น

```bash
scripts/restore-test.sh clean
```

**1.5 เก็บสำเนาไว้นอก VM Terraform (รันบน Mac)** แก้ IP ก่อน

```bash
VM=root@<IP ของ VM Terraform>
mkdir -p ~/k3s-lab-offsite && chmod 700 ~/k3s-lab-offsite && cd ~/k3s-lab-offsite
ssh $VM 'tar -C /srv -cf - longhorn-backup' > longhorn-backup.tar
scp $VM:sealed-secrets-keys/k3s-lab.yaml sealed-key.yaml && chmod 600 *
tar -tf longhorn-backup.tar | grep -v '/$' | wc -l
ssh $VM 'find /srv/longhorn-backup ! -type d | wc -l'
[ "$(shasum -a 256 < sealed-key.yaml)" = "$(ssh $VM sha256sum '<' sealed-secrets-keys/k3s-lab.yaml)" ] && echo key-ok
```

ตัวเลข 2 บรรทัดต้องเท่ากัน และต้องขึ้น `key-ok`

**1.6 เช็กบน host ว่า template ยังอยู่**

```bash
qm config 9000 | grep -E '^(name|template)'
```

ต้องเห็น `template: 1`

## 2. ลบ

ทำเมื่อข้อ 1 ผ่านครบเท่านั้น หลังจุดนี้ Uptime Kuma จะล่มจนกว่าจะจบข้อ 4

```bash
kubectl get backuptargets.longhorn.io default -n longhorn-system -o jsonpath='{.spec.backupTargetURL}' > ~/rebuild-lab/backup-target
cat ~/rebuild-lab/backup-target; echo      # ต้องขึ้น nfs://...
scripts/timing.sh start
terraform -chdir="$TF" destroy
```

อ่านก่อนพิมพ์ `yes`: ต้องเป็น `0 to add, 0 to change, 3 to destroy` และมีแค่ `k3s-1`, `k3s-2`, `k3s-3`

```bash
scripts/timing.sh mark "destroy VMs"
```

## 3. สร้าง

```bash
terraform -chdir="$TF" apply -parallelism=1
```

ต้องเป็น `3 to add, 0 to change, 0 to destroy` ถ้า error กลางทาง ให้รันคำสั่งเดิมซ้ำแล้วอ่าน plan ใหม่

```bash
scripts/timing.sh mark "create VMs"
IPS=$(terraform -chdir="$TF" output -json vms | python3 -c 'import json,sys; print(*json.load(sys.stdin).values())')
echo $IPS
BACKUP_TARGET=$(cat ~/rebuild-lab/backup-target) scripts/bootstrap.sh $IPS
export KUBECONFIG=~/.kube/k3s-lab
```

`bootstrap.sh` ใช้ได้กับ VM ใหม่เท่านั้น ถ้าหยุดหลังเริ่มลง k3s แล้ว ให้ดูข้อ 6

## 4. กู้ข้อมูล Uptime Kuma

```bash
scripts/restore-uptime-kuma.sh
```

ดูบรรทัด `Using ...` ว่าเป็น backup ล่าสุดจริง สคริปต์จะไม่ทับของเดิม ถ้ามีดิสก์อยู่แล้วมันจะหยุดเอง

## 5. ตรวจผล

```bash
scripts/rebuild-check.sh after
scripts/timing.sh report
```

แล้วเปิด port `30301` login ด้วยบัญชีเดิม จำนวน monitor ต้องเท่ากับที่จดไว้ในข้อ 1.4

`~/.kube/config` เดิมใช้กับ cluster ใหม่ไม่ได้แล้ว ถ้าผ่านหมด ให้เปลี่ยน

```bash
cp ~/.kube/config ~/.kube/config.old && install -m 600 ~/.kube/k3s-lab ~/.kube/config
```

รหัสผ่าน Argo CD ก็เป็นรหัสใหม่ อ่านจาก secret `argocd-initial-admin-secret` แล้วเปลี่ยน

## 6. ถ้าติดกลางทาง

| ติดตรงไหน | ทำอย่างไร |
|---|---|
| ข้อ 1 | หยุด cluster เดิมยังอยู่ครบ |
| `terraform apply` | รันซ้ำได้ อ่าน plan ทุกครั้ง |
| `bootstrap.sh` หลังเริ่มลง k3s | ส่ง error มาดูก่อน ถ้าแก้ไม่ได้ ให้ `terraform destroy` VM ชุดใหม่ แล้วเริ่มข้อ 3 อีกรอบ ข้อมูลยังอยู่บน NFS |
| `restore-uptime-kuma.sh` | ส่ง error มาดูก่อน อย่าลบอะไรใน Longhorn |
