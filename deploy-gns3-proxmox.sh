#!/usr/bin/env bash
#
# deploy-gns3-proxmox.sh
#
# Interactive installer: imports the official "GNS3 VM" KVM image (the two
# qcow2 disks from the GNS3 GitHub release) as a Proxmox VE virtual machine.
#
# Run as root on the Proxmox VE host, from an interactive terminal:
#     bash deploy-gns3-proxmox.sh
#
# Every question is validated before the script moves on, and nothing is
# changed until the summary at the end is confirmed. If anything fails after
# that point, the script rolls back: it destroys the VM it created and removes
# its download/extract directory (set KEEP_ON_FAILURE=1 to keep the files).
#
# Network: the wizard asks for DHCP or a static IPv4 address. A static address
# is written to the VM's netplan over SSH after the first boot; if the VM is
# not reachable the script falls back to printing the console instructions.
#
# Requirements: Proxmox VE 7/8, curl, sha256sum, python3, unzip (or xz-utils),
# sshpass (for the static-IP option), and an online, image-capable storage pool.
#
set -euo pipefail

WORKDIR="${WORKDIR:-/var/tmp/gns3-deploy}"
KEEP_ON_FAILURE="${KEEP_ON_FAILURE:-0}"
VM_USER="${VM_USER:-gns3}"        # GNS3 VM login (default gns3/gns3)
VM_PASS="${VM_PASS:-gns3}"

### ------------------------------- HELPERS --------------------------------

log()  { printf '\033[1;34m[gns3]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[gns3]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[gns3]\033[0m %s\n' "$*" >&2; exit 1; }

ensure_cmd() {
    local cmd=$1 pkg=$2
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log "Installing missing tool '$cmd' ($pkg)"
        apt-get update -qq && apt-get install -y -qq "$pkg"
    fi
}

# Roll back whatever this run created if it exits non-zero. On success the
# download/extract directory is simply removed.
cleanup() {
    local rc=$?
    set +e
    if (( rc == 0 )); then
        rm -rf "$WORKDIR"
        return
    fi
    warn "Failure (exit $rc) - rolling back."
    if [[ -n ${VMID:-} ]] && qm config "$VMID" >/dev/null 2>&1; then
        warn "Removing VM $VMID and its disks"
        qm stop "$VMID" --skiplock >/dev/null 2>&1
        qm destroy "$VMID" --purge >/dev/null 2>&1
        if qm config "$VMID" >/dev/null 2>&1; then
            warn "VM $VMID still exists - remove it manually: qm destroy $VMID --purge"
        else
            warn "VM $VMID removed."
        fi
    fi
    if [[ $KEEP_ON_FAILURE == 1 ]]; then
        warn "KEEP_ON_FAILURE=1 - keeping $WORKDIR"
    else
        rm -rf "$WORKDIR"
        warn "Removed $WORKDIR"
    fi
}
trap cleanup EXIT

# ask "prompt" [default] -> sets REPLY; Enter accepts the default
ask() {
    local prompt=$1 default=${2-} reply
    if [[ -n $default ]]; then
        printf '%s [%s]: ' "$prompt" "$default" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    IFS= read -r reply || { printf '\n' >&2; die "Input aborted."; }
    REPLY=${reply:-$default}
}

# confirm "question" -> true only for y / yes
confirm() {
    local reply
    printf '%s [y/N]: ' "$1" >&2
    IFS= read -r reply || { printf '\n' >&2; return 1; }
    [[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}

# choose "label" option... -> numbered menu, sets REPLY to the chosen option.
# CHOOSE_DEFAULT may hold the 1-based index of the default.
choose() {
    local label=$1; shift
    local opts=("$@") i sel o def
    def=${CHOOSE_DEFAULT:-1}
    printf '\n%s:\n' "$label" >&2
    for i in "${!opts[@]}"; do
        printf '  %2d) %s\n' "$((i + 1))" "${opts[$i]}" >&2
    done
    while true; do
        ask "Select 1-${#opts[@]}" "$def"
        sel=$REPLY
        if [[ $sel =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#opts[@]} )); then
            REPLY=${opts[$((sel - 1))]}
            return 0
        fi
        for o in "${opts[@]}"; do
            if [[ $sel == "$o" ]]; then REPLY=$o; return 0; fi
        done
        warn "Invalid choice '$sel' - enter a number between 1 and ${#opts[@]}."
    done
}

# index_of "value" list... -> prints the 1-based index of value in list
index_of() {
    local needle=$1; shift
    local arr=("$@") i
    for i in "${!arr[@]}"; do
        if [[ ${arr[$i]} == "$needle" ]]; then printf '%s' "$((i + 1))" || true; return 0; fi
    done
    printf '1'
}

# manual_entry -> asks for a GNS3 release tag or a direct image URL
# sets GNS3_LABEL, GNS3_VERSION, GNS3_VM_URL, sha_url
manual_entry() {
    local ans
    while true; do
        ask "GNS3 release tag (e.g. 3.0.5) or full image URL, blank = newest" ""
        ans=$REPLY
        if [[ -z $ans ]]; then
            GNS3_LABEL="newest stable release"; GNS3_VERSION=""; GNS3_VM_URL=""; sha_url=""
            return 0
        fi
        if [[ $ans =~ ^https?:// ]]; then
            GNS3_LABEL="custom URL"; GNS3_VM_URL=$ans; GNS3_VERSION=""; sha_url=""
            return 0
        fi
        ans=${ans#v}
        if curl -fsSL "https://api.github.com/repos/GNS3/gns3-gui/releases/tags/v${ans}" >/dev/null 2>&1; then
            GNS3_LABEL="v${ans}"; GNS3_VERSION=$ans; GNS3_VM_URL=""; sha_url=""
            return 0
        fi
        warn "Release v${ans} not found on GitHub."
    done
}

### ------------------------------ PREFLIGHT -------------------------------

[[ $EUID -eq 0 ]] || die "Run this as root on the Proxmox VE host."
command -v qm        >/dev/null 2>&1 || die "'qm' not found - run this on a Proxmox VE host."
command -v pvesm     >/dev/null 2>&1 || die "'pvesm' not found - run this on a Proxmox VE host."
command -v curl      >/dev/null 2>&1 || die "'curl' not found."
command -v sha256sum >/dev/null 2>&1 || die "'sha256sum' not found."
command -v python3   >/dev/null 2>&1 || die "'python3' not found."
[[ -t 0 ]] || die "This installer is interactive - run it from a terminal (over ssh use: ssh -t root@host)."

### ------------------------------ DISCOVERY -------------------------------

log "Inspecting this Proxmox host..."

mapfile -t ACTIVE_STORAGES < <(pvesm status 2>/dev/null | awk 'NR > 1 && $3 == "active" { print $1 }')
mapfile -t IMAGE_STORAGES < <(
    awk '
        /^[A-Za-z0-9_.-]+:[ \t]/ { name = $2 }
        /^[ \t]+content[ \t]/    { if ($0 ~ /images/) print name }
    ' /etc/pve/storage.cfg 2>/dev/null
)
STORAGES=()
for s in "${IMAGE_STORAGES[@]}"; do
    for a in "${ACTIVE_STORAGES[@]}"; do
        if [[ $s == "$a" ]]; then STORAGES+=("$s"); break; fi
    done
done
[[ ${#STORAGES[@]} -gt 0 ]] || die "No online, image-capable storage pool found (content type 'images')."

mapfile -t BRIDGES < <(ip -o link show type bridge 2>/dev/null | awk -F': ' '{ print $2 }' | cut -d@ -f1 | sort -u)
[[ ${#BRIDGES[@]} -gt 0 ]] || die "No network bridge found on this host."

HOST_CPUS=$(nproc)
HOST_MEM_MB=$(awk '/MemTotal/ { print int($2 / 1024) }' /proc/meminfo)
NEXT_VMID=$(qm nextid 2>/dev/null || echo 100)
mapfile -t VM_NAMES < <(qm list 2>/dev/null | awk 'NR > 1 { print $3 }')

# Nested virtualization is only needed for GNS3 nodes that are VMs themselves.
nested_file=""
[[ -r /sys/module/kvm_intel/parameters/nested ]] && nested_file=/sys/module/kvm_intel/parameters/nested
[[ -r /sys/module/kvm_amd/parameters/nested  ]] && nested_file=/sys/module/kvm_amd/parameters/nested
if [[ -n $nested_file ]]; then
    nested_val=$(cat "$nested_file")
    if [[ $nested_val != "Y" && $nested_val != "1" ]]; then
        warn "Nested virtualization is NOT enabled ($nested_file = $nested_val)."
        warn "GNS3 nodes that are themselves VMs will fail to start - see"
        warn "https://pve.proxmox.com/wiki/Nested_Virtualization"
    fi
fi

log "Host: ${HOST_CPUS} cores, ${HOST_MEM_MB} MiB RAM, ${#STORAGES[@]} storage pool(s), ${#BRIDGES[@]} bridge(s)"

### -------------------------------- WIZARD ---------------------------------

printf '\n==================== GNS3 VM deployment wizard ====================\n' >&2

# --- VM ID ---------------------------------------------------------------
while true; do
    ask "VM ID for the new VM" "${VMID:-$NEXT_VMID}"
    ans=$REPLY
    if ! [[ $ans =~ ^[0-9]+$ ]]; then warn "VM ID must be a whole number."; continue; fi
    if (( ans < 100 )); then warn "VM ID must be 100 or greater."; continue; fi
    if qm config "$ans" >/dev/null 2>&1; then
        warn "VM $ans already exists - pick another ID (or remove that VM first)."
        continue
    fi
    VMID=$ans; break
done

# --- VM name -------------------------------------------------------------
while true; do
    ask "VM name" "${VM_NAME:-gns3}"
    ans=$REPLY
    if ! [[ $ans =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
        warn "Use letters, digits, '.' or '-' and start with a letter or digit."
        continue
    fi
    if printf '%s\n' "${VM_NAMES[@]:-}" | grep -qxF "$ans"; then
        warn "A VM named '$ans' already exists."
        continue
    fi
    VM_NAME=$ans; break
done

# --- storage -------------------------------------------------------------
CHOOSE_DEFAULT=$(index_of "${STORAGE:-${STORAGES[0]}}" "${STORAGES[@]}")
while true; do
    choose "Storage pool for the two disks" "${STORAGES[@]}"
    ans=$REPLY
    if printf '%s\n' "${STORAGES[@]}" | grep -qxF "$ans"; then STORAGE=$ans; break; fi
    warn "Storage '$ans' is not an online, image-capable pool on this host."
done

# --- bridge --------------------------------------------------------------
CHOOSE_DEFAULT=$(index_of "${BRIDGE:-${BRIDGES[0]}}" "${BRIDGES[@]}")
while true; do
    choose "Bridge for the management NIC" "${BRIDGES[@]}"
    ans=$REPLY
    if printf '%s\n' "${BRIDGES[@]}" | grep -qxF "$ans"; then BRIDGE=$ans; break; fi
    warn "Bridge '$ans' does not exist on this host."
done

# --- VLAN ----------------------------------------------------------------
while true; do
    ask "VLAN tag for the management NIC (blank = untagged)" "${VLAN:-}"
    ans=$REPLY
    if [[ -z $ans ]]; then VLAN=""; break; fi
    if [[ $ans =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= 4094 )); then VLAN=$ans; break; fi
    warn "VLAN must be a number between 1 and 4094, or blank for untagged."
done

# --- IP configuration ----------------------------------------------------
CHOOSE_DEFAULT=1
choose "IP configuration for the GNS3 VM management NIC" \
    "DHCP (address assigned by your network)" \
    "Static IPv4 (written to the VM's netplan after first boot)"
if [[ $REPLY == Static* ]]; then
    NET_MODE=static
    while true; do
        ask "Static IPv4 address with prefix length (e.g. 192.168.10.50/24)" "${STATIC_IP:-}"
        ans=$REPLY
        if python3 -c 'import ipaddress,sys; ipaddress.IPv4Interface(sys.argv[1])' "$ans" 2>/dev/null; then
            STATIC_IP=$ans; break
        fi
        warn "Not a valid IPv4 address/prefix - example: 192.168.10.50/24"
    done
    while true; do
        ask "Default gateway (IPv4)" "${GATEWAY:-}"
        ans=$REPLY
        if python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$ans" 2>/dev/null; then
            GATEWAY=$ans; break
        fi
        warn "Not a valid IPv4 address - example: 192.168.10.1"
    done
    while true; do
        ask "DNS servers, comma-separated (blank = none)" "${DNS_SERVERS:-}"
        ans=${REPLY// /}
        if [[ -z $ans ]]; then DNS_SERVERS=""; break; fi
        ok=1
        IFS=',' read -r -a dns_arr <<< "$ans"
        for d in "${dns_arr[@]}"; do
            python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$d" 2>/dev/null || ok=0
        done
        if (( ok )); then DNS_SERVERS=$ans; break; fi
        warn "Each entry must be a valid IPv4 address, separated by commas."
    done
else
    NET_MODE=dhcp
    STATIC_IP=""; GATEWAY=""; DNS_SERVERS=""
fi

# --- CPU cores -----------------------------------------------------------
default_cores=${CORES:-4}
(( default_cores > HOST_CPUS )) && default_cores=$HOST_CPUS
while true; do
    ask "CPU cores for the GNS3 VM (1-${HOST_CPUS})" "$default_cores"
    ans=$REPLY
    if [[ $ans =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= HOST_CPUS )); then CORES=$ans; break; fi
    warn "Enter a whole number between 1 and ${HOST_CPUS}."
done

# --- RAM -----------------------------------------------------------------
default_memory=${MEMORY:-8192}
(( default_memory > HOST_MEM_MB )) && default_memory=$(( HOST_MEM_MB / 2 ))
while true; do
    ask "RAM in MiB (512-${HOST_MEM_MB})" "$default_memory"
    ans=$REPLY
    if [[ $ans =~ ^[0-9]+$ ]] && (( ans >= 512 && ans <= HOST_MEM_MB )); then MEMORY=$ans; break; fi
    warn "Enter a whole number between 512 and ${HOST_MEM_MB} MiB."
done

# --- data disk -----------------------------------------------------------
while true; do
    ask "Data disk (scsi1) size in GiB - 0 keeps the shipped size" "${DISK2_SIZE:-0}"
    ans=$REPLY
    if [[ $ans =~ ^[0-9]+$ ]]; then DISK2_SIZE=$ans; break; fi
    warn "Enter a whole number (0 = leave as shipped)."
done

# --- GNS3 release --------------------------------------------------------
log "Fetching the GNS3 release list from GitHub..."
REL_TAGS=(); REL_URLS=(); REL_SHAS=()
while IFS=$'\t' read -r tag url sha; do
    [[ -n $tag ]] || continue
    REL_TAGS+=("$tag"); REL_URLS+=("$url"); REL_SHAS+=("$sha")
done < <(
    curl -fsSL "https://api.github.com/repos/GNS3/gns3-gui/releases?per_page=30" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    rel = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for r in rel:
    if r.get("draft") or r.get("prerelease"):
        continue
    assets = r.get("assets", [])
    kvm = [a for a in assets if "GNS3.VM.KVM" in a["name"]
           and (a["name"].endswith(".zip") or a["name"].endswith(".tar.xz"))]
    if not kvm:
        continue
    sha = [a for a in assets if "GNS3.VM.KVM" in a["name"] and a["name"].endswith(".sha256")]
    print("%s\t%s\t%s" % (r["tag_name"], kvm[0]["browser_download_url"],
                          sha[0]["browser_download_url"] if sha else ""))
' || true
)

if [[ ${#REL_TAGS[@]} -gt 0 ]]; then
    opts=(); n=0
    for t in "${REL_TAGS[@]}"; do
        opts+=("$t"); n=$((n + 1))
        if (( n >= 8 )); then break; fi
    done
    opts+=("Other (enter a tag or a full image URL)")
    CHOOSE_DEFAULT=1
    choose "GNS3 release (KVM image)" "${opts[@]}"
    sel=$REPLY
    if [[ $sel == "Other"* ]]; then
        manual_entry
    else
        for i in "${!REL_TAGS[@]}"; do
            if [[ ${REL_TAGS[$i]} == "$sel" ]]; then
                GNS3_LABEL=$sel
                GNS3_VM_URL=${REL_URLS[$i]}
                sha_url=${REL_SHAS[$i]}
                GNS3_VERSION=${sel#v}
                break
            fi
        done
    fi
else
    warn "Could not list releases from GitHub - enter one manually."
    manual_entry
fi

### ------------------------------- SUMMARY ---------------------------------

disk2_desc="as shipped"
(( DISK2_SIZE > 0 )) && disk2_desc="${DISK2_SIZE} GiB"

if [[ $NET_MODE == static ]]; then
    net_desc="Static ${STATIC_IP} via ${GATEWAY}"
    [[ -n $DNS_SERVERS ]] && net_desc+=" (DNS ${DNS_SERVERS})"
else
    net_desc="DHCP"
fi

cat >&2 <<EOF

------------------------------ SUMMARY ------------------------------
  VM ID             : ${VMID}
  VM name           : ${VM_NAME}
  Storage pool      : ${STORAGE}
  Bridge            : ${BRIDGE}
  VLAN tag          : ${VLAN:-none}
  IP configuration  : ${net_desc}
  CPU cores         : ${CORES}
  RAM               : ${MEMORY} MiB
  Data disk (scsi1) : ${disk2_desc}
  GNS3 image        : ${GNS3_LABEL}
  Image source      : ${GNS3_VM_URL:-resolved at download time}
----------------------------------------------------------------------
EOF

if ! confirm "Create this VM and import the disks now?"; then
    die "Cancelled - nothing was changed."
fi

### ------------------------- RESOLVE THE IMAGE URL -------------------------

if [[ -z $GNS3_VM_URL ]]; then
    api="https://api.github.com/repos/GNS3/gns3-gui/releases/latest"
    [[ -n $GNS3_VERSION ]] && api="https://api.github.com/repos/GNS3/gns3-gui/releases/tags/v${GNS3_VERSION}"
    log "Resolving the image URL from $api"
    json=$(curl -fsSL -H 'Accept: application/vnd.github+json' "$api") \
        || die "Could not query the GitHub API. Re-run and give a full image URL."

    GNS3_VM_URL=$(printf '%s' "$json" \
        | grep -oE '"browser_download_url": *"[^"]*GNS3\.VM\.KVM\.[^"]*\.(zip|tar\.xz)"' \
        | head -n1 \
        | sed -E 's/.*"(https[^"]+)".*/\1/' || true)
    [[ -n $GNS3_VM_URL ]] || die "No GNS3.VM.KVM asset in that release. Re-run and give a full image URL."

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

if [[ -n ${sha_url:-} ]]; then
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
    warn "No checksum URL known - skipping verification."
fi

### -------------------------------- EXTRACT ---------------------------------

case $archive in
    *.zip)
        ensure_cmd unzip unzip
        ;;
    *.tar.xz)
        ensure_cmd xz xz-utils
        ;;
    *)
        die "Unrecognised archive type: $archive (expected .zip or .tar.xz)"
        ;;
esac

extract_dir="$WORKDIR/gns3-vm"
# If a previous run already unpacked this archive, reuse it.
if [[ -z $(find "$extract_dir" -type f -iname '*.qcow2' 2>/dev/null | head -n1) ]]; then
    log "Extracting $(basename "$archive")"
    mkdir -p "$extract_dir"
    case $archive in
        *.zip)    unzip -oq "$archive" -d "$extract_dir" ;;
        *.tar.xz) tar -xJf "$archive" -C "$extract_dir" ;;
    esac
fi

# The KVM images are the two qcow2 disks; their names differ between releases
# ("GNS3 VM-disk001.qcow2" in the .zip archives, "gns3vm-disk1.qcow2" in the
# .tar.xz archives), so sort all qcow2 files and take the first two.
mapfile -t QCOWS < <(find "$extract_dir" -type f -iname '*.qcow2' | sort -V)
if (( ${#QCOWS[@]} < 2 )); then
    warn "Expected two .qcow2 disks in $extract_dir, found ${#QCOWS[@]}."
    warn "Files found:"
    find "$extract_dir" -maxdepth 3 -type f -printf '  %p\n' >&2 2>/dev/null || true
    die "Cannot continue without the two disk images."
fi
disk1=${QCOWS[0]}
disk2=${QCOWS[1]}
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
    local file=$1 target=$2 unused vol out
    if qm disk import --help 2>&1 | grep -q -- '--target-disk'; then
        qm disk import "$VMID" "$file" "$STORAGE" --target-disk "$target"
    else
        # Older qm: import as unusedN, then move it onto the target bus.
        out=$(qm disk import "$VMID" "$file" "$STORAGE" 2>&1) || { echo "$out" >&2; return 1; }
        unused=$(printf '%s' "$out" | grep -oE 'unused[0-9]+' | tail -n1)
        [[ -n $unused ]] || { echo "$out" >&2; die "Could not detect imported disk for $file"; }
        vol=$(qm config "$VMID" | awk -F': ' -v k="$unused" '$1 == k { print $2 }')
        qm set "$VMID" "--${target}" "$vol"
        # Moving the volume onto a bus can consume the unusedN entry itself.
        qm set "$VMID" --delete "$unused" >/dev/null 2>&1 || true
    fi
}

log "Importing OS disk -> scsi0 on $STORAGE"
import_disk "$disk1" scsi0

log "Importing data disk -> scsi1 on $STORAGE"
import_disk "$disk2" scsi1

qm disk rescan --vmid "$VMID" >/dev/null 2>&1 || true

# Grow scsi1 to DISK2_SIZE GiB, but only when the shipped disk is smaller:
# qm refuses to shrink, and the GNS3 data disk already has a large virtual size.
disk2_gib() {
    local vol path bytes
    vol=$(qm config "$VMID" | awk -F': ' '$1 == "scsi1" { print $2 }' | cut -d, -f1)
    path=$(pvesm path "$vol" 2>/dev/null) || return 1
    bytes=$(qemu-img info --output=json "$path" 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["virtual-size"])' 2>/dev/null) || return 1
    printf '%s' "$(( bytes / 1024 / 1024 / 1024 ))"
}

if (( DISK2_SIZE > 0 )); then
    current_gib=$(disk2_gib || true)
    if [[ -z ${current_gib:-} ]]; then
        warn "Could not determine the current size of scsi1 - not resizing."
    elif (( DISK2_SIZE > current_gib )); then
        log "Growing scsi1 from ${current_gib} GiB to ${DISK2_SIZE} GiB"
        qm disk resize "$VMID" scsi1 "${DISK2_SIZE}G" \
            || warn "Resize failed - scsi1 stays at ${current_gib} GiB."
    else
        log "scsi1 is already ${current_gib} GiB (>= ${DISK2_SIZE} GiB) - no resize needed"
    fi
fi

qm set "$VMID" --boot order=scsi0

### --------------------------------- START ----------------------------------

log "Starting VM $VMID"
qm start "$VMID"

mac=$(qm config "$VMID" | awk -F'[=,]' '/^net0:/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$/) print $i }')

### ---------------------- STATIC IP (AFTER FIRST BOOT) ---------------------

if [[ $NET_MODE == static ]]; then
    ensure_cmd sshpass sshpass

    vm_ssh() {  # $1 = address, rest = remote command
        local addr=$1; shift
        sshpass -p "$VM_PASS" ssh \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o ConnectTimeout=5 -o LogLevel=ERROR \
            "${VM_USER}@${addr}" "$@"
    }

    guest_ip() {
        local out=""
        out=$(qm guest cmd "$VMID" network-get-interfaces 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for n in data:
    for a in n.get("ip-addresses", []):
        ip = a.get("ip-address", "")
        if a.get("ip-address-type") == "ipv4" and not ip.startswith("127."):
            print(ip); sys.exit(0)
' 2>/dev/null || true)
        if [[ -z $out && -n ${mac:-} ]]; then
            out=$(ip -4 neigh show 2>/dev/null \
                | awk -v m="$mac" 'index(tolower($0), tolower(m)) { print $1; exit }' || true)
        fi
        printf '%s' "${out:-}"
    }

    log "Waiting for the GNS3 VM to report an address (needed to apply the static config)..."
    boot_ip=""
    for _ in $(seq 1 40); do
        boot_ip=$(guest_ip)
        [[ -n $boot_ip ]] && break
        sleep 3
    done

    applied=0
    if [[ -z $boot_ip ]]; then
        warn "The VM did not report an address within ~2 minutes (no DHCP on this network?)."
    else
        log "VM is reachable at $boot_ip - waiting for SSH"
        ssh_ok=0
        for _ in $(seq 1 20); do
            if vm_ssh "$boot_ip" true >/dev/null 2>&1; then ssh_ok=1; break; fi
            sleep 3
        done

        if (( ssh_ok == 0 )); then
            warn "SSH to $boot_ip did not come up - the static address was not applied."
        else
            iface=$(vm_ssh "$boot_ip" "ip -o -4 route show default | awk '{print \$5}'" 2>/dev/null | head -n1)
            [[ -n $iface ]] || iface=eth0
            log "Configuring ${iface} inside the VM: ${STATIC_IP} via ${GATEWAY}"

            write_netplan() {   # $1 = file, $2 = routes|gateway4
                local out=$1 mode=$2 dns_block=""
                if [[ -n $DNS_SERVERS ]]; then
                    dns_block="      nameservers:
        addresses: [${DNS_SERVERS}]
"
                fi
                {
                    printf 'network:\n  version: 2\n  renderer: networkd\n  ethernets:\n    %s:\n' "$iface"
                    printf '      dhcp4: false\n      addresses: [%s]\n' "$STATIC_IP"
                    if [[ $mode == routes ]]; then
                        printf '      routes:\n        - to: default\n          via: %s\n' "$GATEWAY"
                    else
                        printf '      gateway4: %s\n' "$GATEWAY"
                    fi
                    printf '%s' "$dns_block"
                } > "$out"
            }

            for variant in routes gateway4; do
                write_netplan "$WORKDIR/99-gns3-proxmox-static.yaml" "$variant"
                sshpass -p "$VM_PASS" scp -q \
                    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                    "$WORKDIR/99-gns3-proxmox-static.yaml" \
                    "${VM_USER}@${boot_ip}:/tmp/99-gns3-proxmox-static.yaml" 2>/dev/null || true

                if vm_ssh "$boot_ip" "sudo -n true" >/dev/null 2>&1; then
                    run="sudo -n"
                else
                    run="echo '$VM_PASS' | sudo -S"
                fi

                if vm_ssh "$boot_ip" "$run install -m 600 /tmp/99-gns3-proxmox-static.yaml /etc/netplan/99-gns3-proxmox-static.yaml && $run netplan apply" >/dev/null 2>&1; then
                    applied=1
                    break
                fi
                warn "netplan ($variant syntax) failed - retrying with the other syntax."
            done

            if (( applied == 1 )); then
                sleep 5
                if vm_ssh "$STATIC_IP" true >/dev/null 2>&1; then
                    log "Static address applied - VM answers on ${STATIC_IP}"
                else
                    warn "netplan was applied but ${STATIC_IP} does not answer yet."
                    warn "Check from the Proxmox console: ip addr show ${iface}"
                fi
            else
                warn "Could not apply the static configuration over SSH."
            fi
        fi
    fi

    if (( applied == 0 )); then
        warn "Set the address from the GNS3 VM console: option 'Network', or edit"
        warn "  /etc/netplan/99-gns3-proxmox-static.yaml  as gns3/gns3 and run 'sudo netplan apply'."
    fi
fi

### ---------------------------------- DONE ----------------------------------

describe_addr="${STATIC_IP}"
[[ $NET_MODE == dhcp ]] && describe_addr="the DHCP address shown on the console"

cat <<EOF

===========================================================================
GNS3 VM $VMID ("$VM_NAME") is running.

1. Open the VM console in the Proxmox UI. On first boot the GNS3 VM menu
   prints the address and Web UI URL.

2. Default credentials (change them!):
     - SSH / console login:   gns3 / gns3
     - GNS3 Web UI (3.x):     admin / admin   at  http://<VM-IP>/
       (older 2.x VMs: port 3080, and the GNS3 client connects on 80/3080)

3. In the GNS3 desktop client:  Edit > Preferences > Server > Remote server
   and add host = <VM-IP>, port = the port shown on the console (80 on 3.x).

4. Address: ${describe_addr}
   If the VM does not get a network address, check bridge '$BRIDGE' and the
   VLAN tag. NIC MAC for DHCP lease lookups: ${mac:-unknown}

Tip: ssh gns3@<VM-IP>  then  sudo passwd gns3 .  Images and projects live
on the second disk (scsi1).
===========================================================================
EOF
