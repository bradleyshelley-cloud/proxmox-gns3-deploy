# proxmox-gns3-deploy

Interactive installer that deploys the official GNS3 VM (KVM image) onto Proxmox VE in
one pass.

`deploy-gns3-proxmox.sh` asks you every setting up front — VM ID, name, storage pool,
bridge, VLAN, IP configuration, CPU, RAM, data-disk size and GNS3 release — validates
each answer before moving on, shows a summary, and only then downloads the image,
imports its two qcow2 disks into a new Proxmox VM (`scsi0` = OS, `scsi1` = data) and
boots it.

**If anything fails after you confirm, the script rolls itself back**: the VM it created
is destroyed (including its disks) and the download/extract directory
(`/var/tmp/gns3-deploy`) is removed. Set `KEEP_ON_FAILURE=1` to keep the downloaded
files for inspection.

## Requirements

- Proxmox VE 7 or 8, run as root on the PVE host, from an interactive terminal
  (`ssh -t root@host` if you are remote)
- `curl`, `sha256sum`, `python3` (plus `unzip`, or `xz-utils` for 3.1+ `.tar.xz` archives)
- For the static-IP option: the `nbd` kernel module and `qemu-nbd` (from `qemu-utils`,
  installed automatically if missing)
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
| IP configuration | DHCP or static IPv4 (`a.b.c.d/prefix`, gateway, optional DNS — all validated) | DHCP |
| CPU cores | 1 … host cores | 4 |
| RAM (MiB) | 512 … host RAM | 8192 |
| Data disk (scsi1) | whole number of GiB; `0` keeps shipped size | 0 |
| GNS3 release | latest 8 stable releases that ship a KVM image, plus "Other" for a tag/URL | newest |

After the last answer a summary is printed and you must confirm (`y`) before anything is
created. Answering anything else cancels with nothing changed.

## Network configuration

**DHCP (default)** — nothing is written into the guest; the GNS3 VM picks up an address
from your network and shows it on its console.

**Static IPv4** — the address is written into the OS disk **before the VM is imported**,
so the VM boots straight onto the static address and never needs DHCP (no SSH, no guest
agent, no network access at all):

1. The script attaches `disk001` (the OS image) to a free `/dev/nbdX` with `qemu-nbd`.
2. Mounts the root filesystem (plain partition, or LVM volume if the image uses LVM).
3. Writes `/etc/netplan/90_gns3vm_static_netcfg.yaml` — the same file the GNS3 VM's own
   *Network* console menu edits. It sets `eth0: dhcp4: no`, the address/prefix, the
   default route and any DNS servers. The file sorts after the image's default
   `80_gns3vm_default_netcfg.yaml` (`dhcp4: yes` for eth0), so it wins.
4. Uses `routes:` syntax on Ubuntu 22.04+ and `gateway4:` on older releases.
5. Unmounts, disconnects `qemu-nbd` and continues with the normal import/boot.

If the image can't be patched (no `nbd` module, no `/etc/netplan` found, mount fails)
the script stops with an explanatory error and rolls back rather than booting a VM with
the wrong address.

## Rollback on failure

A failure at any point after the confirmation triggers a rollback:

- the VM created by this run is stopped and `qm destroy --purge`d (disks included)
- `/var/tmp/gns3-deploy` is deleted, so a half-downloaded archive is not left behind

Because the VM is only destroyed when `qm config <VMID>` succeeds, a pre-existing VM is
never touched — the wizard refuses to reuse an existing VMID in the first place.

To diagnose a failure without losing the download, run with:

```bash
KEEP_ON_FAILURE=1 bash deploy-gns3-proxmox.sh
```

## Non-interactive overrides

Every prompt has a default that can still be preset through the environment, e.g.:

```bash
VMID=2025 STORAGE=local-zfs CORES=8 MEMORY=16384 BRIDGE=vmbr0 VLAN=102 \
  STATIC_IP=10.0.0.50/24 GATEWAY=10.0.0.1 DNS_SERVERS=10.0.0.2 DISK2_SIZE=200 \
  bash deploy-gns3-proxmox.sh
```

Those values are only offered as defaults — the prompts still appear and you can accept
or change them.

## After it boots

1. Open the VM console in the Proxmox UI. On first boot the GNS3 VM menu prints the
   address and Web UI URL.
2. Default credentials — change both:
   - SSH / console: `gns3` / `gns3` (`sudo passwd gns3`)
   - GNS3 Web UI 3.x: `admin` / `admin` at `http://<VM-IP>/`
   - Older 2.x VMs use port `3080`
3. In the GNS3 desktop client: **Edit → Preferences → Server → Remote server**, host =
   VM IP, port as shown on the console (80 on 3.x).

The script prints the VM's `net0` MAC address for matching a DHCP lease. The data disk
(`scsi1`) holds GNS3 images and projects; if you ask for a larger size the script only
resizes when the shipped disk is actually smaller (it never shrinks), then you expand
the filesystem inside the guest.

## What the script does after you confirm

1. Resolves the chosen `GNS3.VM.KVM` asset (and its `.sha256` when published)
2. Downloads it (~1.2 GB, cached in `/var/tmp/gns3-deploy` and re-used on retry) and
   verifies SHA-256 when available
3. Extracts and finds the two `*.qcow2` disks (filenames differ between releases)
4. For static IPv4: mounts the OS image via `qemu-nbd` and writes the netplan file
5. `qm create` with `virtio-scsi-single`, `--cpu host`, `--ostype l26`, `--onboot 1`
6. Imports both disks to `scsi0` / `scsi1` (falls back to the old `unusedN` import on older `qm`)
7. `qm disk rescan`, resize only if the target size is larger, boot order `scsi0`, `qm start`

## Notes

- No checksum is mandatory: a missing `.sha256` asset only produces a warning.
- The script refuses to touch an existing VM ID, so re-running it can never overwrite a VM.
- On failure the VM and the work directory are removed; use `KEEP_ON_FAILURE=1` to keep
  the files.
