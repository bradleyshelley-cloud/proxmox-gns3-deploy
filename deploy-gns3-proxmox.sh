#!/usr/bin/env bash
#
# deploy-gns3-proxmox.sh
#
# Imports the official "GNS3 VM" KVM image (the two qcow2 disks published in
# the GNS3 GitHub release) as a Proxmox VE virtual machine, using the VMID,
# storage pool and bridge you choose below.
#
# Run as root on the Proxmox VE host:
#     bash deploy-gns3-proxmox.sh
#
# Everything in the CONFIG block can also be overridden from the environment:
#     STORAGE=local-zfs VMID=2025 CORES=8 MEMORY=16384 bash deploy-gns3-proxmox.sh
#
# Requirements on the host:
#   - Proxmox VE 7/8 (uses `qm`, `pvesm`)
#   - curl, unzip (or tar+xz for 3.1+ tarballs), sha256sum
#   - An image-capable storage pool (LVM-thin, ZFS, directory, NFS, Ceph)
#   - Nested virtualization enabled if GNS3 will run QEMU/KVM nodes itself
#
set -euo pipefail

### ------------------------------- CONFIG ---------------------------------

VMID="${VMID:-2021}"                    # new VM ID; must not already exist
VM_NAME="${VM_NAME:-gns3}"              # VM name in Proxmox
STORAGE="${STORAGE:-local-lvm}"         # target storage for both disks
BRIDGE="${BRIDGE:-vmbr0}"               # host bridge for the management NIC
VLAN="${VLAN:-}"                        # optional 802.1Q tag, e.g. VLAN=102

CORES="${CORES:-4}"                     # CPU cores for the GNS3 VM
MEMORY="${MEMORY:-8192}"                # RAM in MiB (4096 minimum, 8192+ recommended)
DISK2_SIZE="${DISK2_SIZE:-0}"           # GiB to grow the data disk (scsi1); 0 = leave as shipped

# Leave both empty to auto-download the newest stable GNS3 release.
GNS3_VERSION="${GNS3_VERSION:-}"        # e.g. "3.0.5" (must match a tag "v3.0.5")
GNS3_VM_URL="${GNS3_VM_URL:-}"          # or a direct URL to a GNS3.VM.KVM.*.zip / .tar.xz

WORKDIR="${WORKDIR:-/var/tmp/gns3-deploy}"

### ------------------------------- HELPERS --------------------------------

log()  { printf '\033[1;34m[gns3]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[gns3]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[gns3]\033[0m %s\n' "$*" >&2; exit 1; }

ensure_cmd() {
    local cmd=$1 pkg=$2
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log "Installing missing tool '$cmd' ($pkg)"
        apt-get update -qq && apt-get install -y -qq "$pkg"
    fi
}

### ------------------------------ PREFLIGHT -------------------------------

[[ $EUID -eq 0 ]] || die "Run this as root on the Proxmox VE host."
command -v qm    >/dev/null 2>&1 || die "'qm' not found - run this on a Proxmox VE host."
command -v pvesm >/dev/null 2>&1 || die "'pvesm' not found - run this on a Proxmox VE host."
command -v curl  >/dev/null 2>&1 || die "'curl' not found."
command -v sha256sum >/dev/null 2>&1 || die "'sha256sum' not found."

if qm config "$VMID" >/dev/null 2>&1; then
    die "VMID $VMID already exists. Pick another VMID or remove the existing VM first."
fi

if ! pvesm status --storage "$STORAGE" >/dev/null 2>&1; then
    die "Storage '$STORAGE' does not exist on this node. Check 'pvesm status'."
fi

ip link show "$BRIDGE" >/dev/null 2>&1 || warn "Bridge '$BRIDGE' not found on this host - the VM will have no network until you fix it."

# Nested virtualization is only needed for GNS3 nodes that run QEMU inside the VM.
nested_file=""
[[ -r /sys/module/kvm_intel/parameters/nested ]] && nested_file=/sys/module/kvm_intel/parameters/nested
[[ -r /sys/module/kvm_amd/parameters/nested  ]] && nested_file=/sys/module/kvm_amd/parameters/nested
if [[ -n $nested_file ]]; then
    nested_val=$(cat "$nested_file")
    if [[ $nested_val != "Y" && $nested_val != "1" ]]; then
        warn "Nested virtualization is NOT enabled ($nested_file = $nested_val)."
        warn "GNS3 nodes that are themselves VMs will fail to start. See:"
        warn "  https://pve.proxmox.com/wiki/Nested_Virtualization"
    fi
fi

### ------------------------- RESOLVE THE IMAGE URL -------------------------

api="https://api.github.com/repos/GNS3/gns3-gui/releases/latest"
[[ -n $GNS3_VERSION ]] && api="https://api.github.com/repos/GNS3/gns3-gui/releases/tags/v${GNS3_VERSION}"

sha_url=""
if [[ -z $GNS3_VM_URL ]]; then
    log "Querying GNS3 releases for the KVM image ($api)"
    json=$(curl -fsSL -H 'Accept: application/vnd.github+json' "$api") \
        || die "Could not query the GitHub API. Set GNS3_VM_URL directly to skip this."

    GNS3_VM_URL=$(printf '%s' "$json" \
        | grep -oE '"browser_download_url": *"[^"]*GNS3\.VM\.KVM\.[^"]*\.(zip|tar\.xz)"' \
        | head -n1 \
        | sed -E 's/.*"(https[^"]+)".*/\1/' || true)

    [[ -n $GNS3_VM_URL ]] || die "No GNS3.VM.KVM asset found in that release. Set GNS3_VM_URL manually."

    sha_url=$(printf '%s' "$json" \
        | grep -oE '"browser_download_url": *"[^"]*GNS3\.VM\.KVM\.[^"]*\.(zip|tar\.xz)\.sha256"' \
        | head -n1 \
        | sed -E 's/.*"(https[^"]+)".*/\1/' || true)
fi

log "Image: $GNS3_VM_URL"

### ------------------------------- DOWNLOAD --------------------------------

mkdir -p "$WORKDIR"
chmod 700 "$WORKDIR"

archive="$WORKDIR/$(basename "${GNS3_VM_URL%%\?*}")"
if [[ -s $archive ]]; then
    log "Reusing already downloaded $archive"
else
    log "Downloading $(basename "$archive") (~1.2 GB)"
    curl -fL --retry 3 --retry-delay 5 -o "$archive" "$GNS3_VM_URL" \
        || die "Download failed."
fi

if [[ -n $sha_url ]]; then
    log "Verifying SHA-256 checksum"
    if curl -fsSL -o "$archive.sha256" "$sha_url" 2>/dev/null && [[ -s $archive.sha256 ]]; then
        expected=$(awk '{print $1}' "$archive.sha256")
        actual=$(sha256sum "$archive" | awk '{print $1}')
        [[ $expected == "$actual" ]] || die "Checksum mismatch for $archive (expected $expected, got $actual)."
        log "Checksum OK"
    else
        warn "No .sha256 file available for this asset - skipping verification."
    fi
else
    warn "No checksum URL known (custom image URL) - skipping verification."
fi

### -------------------------------- EXTRACT ---------------------------------

case $archive in
    *.zip)
        ensure_cmd unzip unzip
        log "Extracting zip archive"
        unzip -oq "$archive" -d "$WORKDIR/gns3-vm"
        ;;
    *.tar.xz)
        ensure_cmd xz xz-utils
        log "Extracting tar.xz archive"
        mkdir -p "$WORKDIR/gns3-vm"
        tar -xJf "$archive" -C "$WORKDIR/gns3-vm"
        ;;
    *)
        die "Unrecognised archive type: $archive (expected .zip or .tar.xz)"
        ;;
esac

disk1=$(find "$WORKDIR/gns3-vm" -type f -iname '*disk001*.qcow2' | head -n1)
disk2=$(find "$WORKDIR/gns3-vm" -type f -iname '*disk002*.qcow2' | head -n1)
[[ -n $disk1 ]] || die "disk001 qcow2 not found inside the archive."
[[ -n $disk2 ]] || die "disk002 qcow2 not found inside the archive."
log "OS disk:   $(basename "$disk1")"
log "Data disk: $(basename "$disk2")"

### ------------------------------- CREATE VM --------------------------------

net0="virtio,bridge=${BRIDGE}"
[[ -n $VLAN ]] && net0+=",tag=${VLAN}"

log "Creating VM $VMID ($VM_NAME): ${CORES} vCPU, ${MEMORY} MiB RAM, net0=$net0"
qm create "$VMID" \
    --name "$VM_NAME" \
    --ostype l26 \
    --cpu host \
    --cores "$CORES" \
    --memory "$MEMORY" \
    --scsihw virtio-scsi-single \
    --net0 "$net0" \
    --ide2 none,media=cdrom \
    --onboot 1 \
    --boot order=scsi0

import_disk() {
    # $1 = qcow2 path, $2 = target bus (scsi0 / scsi1)
    local file=$1 target=$2 unused vol
    if qm disk import --help 2>&1 | grep -q -- '--target-disk'; then
        qm disk import "$VMID" "$file" "$STORAGE" --target-disk "$target"
    else
        # Older qm: import as unusedN, then move it onto the target bus.
        local out
        out=$(qm disk import "$VMID" "$file" "$STORAGE" 2>&1) || { echo "$out" >&2; return 1; }
        unused=$(printf '%s' "$out" | grep -oE 'unused[0-9]+' | tail -n1)
        [[ -n $unused ]] || { echo "$out" >&2; die "Could not detect imported disk for $file"; }
        vol=$(qm config "$VMID" | awk -F': ' -v k="$unused" '$1==k {print $2}')
        qm set "$VMID" "--${target}" "$vol"
        qm set "$VMID" --delete "$unused"
    fi
}

log "Importing OS disk -> scsi0 on $STORAGE"
import_disk "$disk1" scsi0

log "Importing data disk -> scsi1 on $STORAGE"
import_disk "$disk2" scsi1

qm disk rescan --vmid "$VMID" >/dev/null 2>&1 || true

if (( DISK2_SIZE > 0 )); then
    log "Growing scsi1 to ${DISK2_SIZE} GiB"
    qm disk resize "$VMID" scsi1 "${DISK2_SIZE}G"
fi

qm set "$VMID" --boot order=scsi0

### --------------------------------- START ----------------------------------

log "Starting VM $VMID"
qm start "$VMID"

cleanup() {
    rc=$?
    if (( rc == 0 )); then rm -rf "$WORKDIR"; fi
}
trap cleanup EXIT

mac=$(qm config "$VMID" | awk -F'[=,]' '/^net0:/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$/) print $i}')

cat <<EOF

===========================================================================
GNS3 VM $VMID ("$VM_NAME") is running.

1. Open the VM console in the Proxmox UI (or wait ~1 minute) to see the
   GNS3 VM menu. On first boot it asks whether to use DHCP or a static IP.
   The console shows the VM's IP address and the exact Web UI URL/port.

2. Default credentials (change them!):
     - SSH / console login:   gns3 / gns3
     - GNS3 Web UI (3.x):     admin / admin   at  http://<VM-IP>/
       (older 2.x VMs: port 3080, and the GNS3 client connects on 80/3080)

3. In the GNS3 desktop client:  Edit > Preferences > Server > Remote server
   and add host = <VM-IP>, port = the port shown on the console (80 on 3.x).

4. If the VM does not come up with a network address, check that bridge
   '$BRIDGE' exists and that the management VLAN (if any) is correct.
   NIC MAC for DHCP lease lookups: ${mac:-unknown}

Tip: connect with   ssh gns3@<VM-IP>   and change the password with
     'sudo passwd gns3'. Images/projects live on the second disk (scsi1).
===========================================================================
EOF
