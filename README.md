# proxmox-gns3-deploy

Interactive installer that deploys the official GNS3 VM (KVM image) onto Proxmox VE in
one pass.

`deploy-gns3-proxmox.sh` asks you every setting up front — VM ID, name, storage pool,
bridge, VLAN, CPU, RAM, data-disk size and GNS3 release — validates each answer before
moving on, shows a summary, and only then downloads the image, imports its two qcow2
disks into a new Proxmox VM (`scsi0` = OS, `scsi1` = data) and boots it.

## Requirements

- Proxmox VE 7 or 8, run as root on the PVE host, from an interactive terminal
  (`ssh -t root@host` if you are remote)
- `curl`, `sha256sum`, `python3` (plus `unzip`, or `xz-utils` for 3.1+ `.tar.xz` archives)
- At least one online storage pool with content type `images`
- Nested virtualization enabled if GNS3 nodes will themselves be QEMU/KVM VMs
  (see [Nested Virtualization](https://pve.proxmox.com/wiki/Nested_Virtualization))

## Usage

```bash
wget https://raw.githubusercontent.com/bradleyshelley-cloud/proxmox-gns3-deploy/main/deploy-gns3-proxmox.sh
bash deploy-gns3-proxmox.sh
```

## The wizard

Answers are checked before the script continues, so an invalid value is refused and the
same question is asked again:

| Prompt | Validation | Default |
|---|---|---|
| VM ID | integer ≥ 100, must not already exist | `qm nextid` |
| VM name | letters/digits/`.`/`-`, must be unique | `gns3` |
| Storage pool | picked from online pools with `images` content | first |
| Bridge | picked from bridges on this host | first |
| VLAN tag | 1–4094, or blank for untagged | blank |
| CPU cores | 1 … host cores | 4 |
| RAM (MiB) | 512 … host RAM | 8192 |
| Data disk (scsi1) | whole number of GiB; `0` keeps shipped size | 0 |
| GNS3 release | latest 8 stable releases that ship a KVM image (or a manual tag/URL) | newest |

After the last answer a summary is printed and you must confirm (`y`) before anything is
created. Answering anything else cancels with nothing changed.

## Non-interactive overrides

Every prompt has a default that can still be preset through the environment, e.g.:

```bash
VMID=2025 STORAGE=local-zfs CORES=8 MEMORY=16384 \
  BRIDGE=vmbr0 VLAN=102 DISK2_SIZE=200 bash deploy-gns3-proxmox.sh
```

Those values are only offered as defaults — the prompts still appear and you can accept
or change them.

## After it boots

1. Open the VM console in the Proxmox UI. On first boot the GNS3 VM menu asks DHCP vs
   static IP and prints the address and Web UI URL.
2. Default credentials — change both:
   - SSH / console: `gns3` / `gns3` (`sudo passwd gns3`)
   - GNS3 Web UI 3.x: `admin` / `admin` at `http://<VM-IP>/`
   - Older 2.x VMs use port `3080`
3. In the GNS3 desktop client: **Edit → Preferences → Server → Remote server**, host =
   VM IP, port as shown on the console (80 on 3.x).

The script prints the VM's `net0` MAC address for matching a DHCP lease. The data disk
(`scsi1`) holds GNS3 images and projects; grow it with `DISK2_SIZE` and then expand
the filesystem inside the guest.

## What the script does after you confirm

1. Resolves the chosen `GNS3.VM.KVM` asset (and its `.sha256` when published)
2. Downloads it (~1.2 GB, cached in `/var/tmp/gns3-deploy` and re-used on retry) and
   verifies SHA-256
3. Extracts and locates `*disk001*.qcow2` and `*disk002*.qcow2`
4. `qm create` with `virtio-scsi-single`, `--cpu host`, `--ostype l26`, `--onboot 1`
5. Imports both disks to `scsi0` / `scsi1` (falls back to the old `unusedN` import on older `qm`)
6. `qm disk rescan`, optional resize, boot order `scsi0`, `qm start`

## Notes

- No checksum is mandatory: a missing `.sha256` asset only produces a warning.
- The script refuses to touch an existing VM ID, so re-running it can never overwrite a VM.
