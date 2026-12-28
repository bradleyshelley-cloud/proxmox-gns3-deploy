# proxmox-gns3-deploy

Deploy the official GNS3 VM (KVM image) onto Proxmox VE in one script.

`deploy-gns3-proxmox.sh` downloads the current `GNS3.VM.KVM.<version>` image from the
[GNS3 GitHub releases](https://github.com/GNS3/gns3-gui/releases), imports its two
qcow2 disks into a new Proxmox VM (`scsi0` = OS, `scsi1` = data), and boots it.

## Requirements

- Proxmox VE 7 or 8, run as root on the PVE host
- `curl`, `sha256sum` (plus `unzip`, or `xz-utils` for 3.1+ `.tar.xz` archives)
- An image-capable storage pool: LVM-thin, ZFS, directory, NFS, Ceph
- Nested virtualization enabled if GNS3 nodes will themselves be QEMU/KVM VMs
  (see [Nested Virtualization](https://pve.proxmox.com/wiki/Nested_Virtualization))

## Usage

```bash
wget https://raw.githubusercontent.com/bradleyshelley-cloud/proxmox-gns3-deploy/main/deploy-gns3-proxmox.sh
bash deploy-gns3-proxmox.sh
```

All settings sit in the CONFIG block at the top and can be overridden by environment
variables:

```bash
STORAGE=local-zfs VMID=2025 CORES=8 MEMORY=16384 \
  BRIDGE=vmbr0 VLAN=102 DISK2_SIZE=200 bash deploy-gns3-proxmox.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `VMID` | `2021` | New VM ID (must not exist) |
| `VM_NAME` | `gns3` | VM name |
| `STORAGE` | `local-lvm` | Target storage for both disks |
| `BRIDGE` | `vmbr0` | Host bridge for the management NIC |
| `VLAN` | _(empty)_ | Optional 802.1Q tag |
| `CORES` | `4` | CPU cores |
| `MEMORY` | `8192` | RAM in MiB |
| `DISK2_SIZE` | `0` | GiB to grow the data disk to; 0 = leave as shipped |
| `GNS3_VERSION` | _(latest)_ | Pin a release tag, e.g. `3.0.5` |
| `GNS3_VM_URL` | _(auto)_ | Direct URL to a `GNS3.VM.KVM.*.zip` / `.tar.xz` |
| `WORKDIR` | `/var/tmp/gns3-deploy` | Download/extract directory (cleaned up on success) |

## After it boots

1. Open the VM console in the Proxmox UI. On first boot the GNS3 VM menu asks DHCP vs
   static and prints the address and Web UI URL.
2. Default credentials — change both:
   - SSH / console: `gns3` / `gns3` (`sudo passwd gns3`)
   - GNS3 Web UI 3.x: `admin` / `admin` at `http://<VM-IP>/`
   - Older 2.x VMs use port `3080`
3. In the GNS3 desktop client: **Edit → Preferences → Server → Remote server**, host =
   VM IP, port as shown on the console (80 on 3.x).

The script prints the VM's `net0` MAC address for matching a DHCP lease. The data disk
(`scsi1`) holds GNS3 images and projects; grow it with `DISK2_SIZE` and then expand
the filesystem inside the guest.

## What the script does

1. Preflight: root, `qm`/`pvesm` present, VMID unused, storage exists, nested-virt warning
2. Resolves the newest (or pinned) `GNS3.VM.KVM` asset via the GitHub API
3. Downloads it, verifies SHA-256 if the release ships a `.sha256` file
4. Extracts and locates `*disk001*.qcow2` and `*disk002*.qcow2`
5. `qm create` with `virtio-scsi-single`, `--cpu host`, `--ostype l26`, `--onboot 1`
6. Imports both disks to `scsi0` / `scsi1` (falls back to the old `unusedN` import on older `qm`)
7. `qm disk rescan`, optional resize, boot order `scsi0`, `qm start`

## Notes

- The image is ~1.2 GB; the download is cached in `WORKDIR` and re-used on retry.
- No checksum is mandatory: missing `.sha256` assets only produce a warning.
- The script is idempotent up to the VMID check — once the VM exists it refuses to
  continue rather than overwriting it.
