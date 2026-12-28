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
# is written into the OS disk BEFORE first boot (netplan file
# 90_gns3vm_static_netcfg.yaml, the same file the GNS3 VM's own Network menu
# edits), so the VM boots onto the address without needing DHCP at all.
#
# Requirements: Proxmox VE 7/8, curl, sha256sum, python3, unzip (or xz-utils),
# and an online, image-capable storage pool.
#
set -euo pipefail

WORKDIR="${WORKDIR:-/var/tmp/gns3-deploy}"
KEEP_ON_FAILURE="${KEEP_ON_FAILURE:-0}"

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

# configure_static_netplan <qcow2>
# Writes /etc/netplan/90_gns3vm_static_netcfg.yaml into the OS image before
# it is imported, so the VM boots straight onto the static address and never
# needs DHCP. The filename is the one the GNS3 VM's own Network menu edits
# and it sorts after 80_gns3vm_default_netcfg.yaml (which sets dhcp4: yes for
# eth0), so it overrides the default DHCP configuration.
configure_static_netplan() {
    local img=$1
    local mnt="$WORKDIR/mnt" nbd="" i dev mounted="" ver="" major=22 vg lv rc=1
    local -a candidates

    modprobe nbd max_part=16 2>/dev/null || {
        warn "Kernel module 'nbd' is not available on this host (modprobe nbd failed)."
        return 1
    }

    for i in $(seq 0 15); do
        [[ -b /dev/nbd$i ]] || continue
        if [[ ! -s /sys/block/nbd$i/pid ]]; then nbd=/dev/nbd$i; break; fi
    done
    [[ -n $nbd ]] || { warn "No free /dev/nbdX device found."; return 1; }

    if ! qemu-nbd --connect="$nbd" --format=qcow2 "$img"; then
        warn "qemu-nbd could not attach $(basename "$img")."
        return 1
    fi

    # make the kernel read the image's partition table
    partprobe "$nbd" >/dev/null 2>&1 || partx -a "$nbd" >/dev/null 2>&1 || true
    sleep 1

    candidates=()
    while read -r dev; do
        [[ -n $dev && $dev != "$nbd" ]] && candidates+=("$dev")
    done < <(lsblk -lnpo NAME "$nbd" 2>/dev/null || true)
    candidates+=("$nbd")

    mkdir -p "$mnt"
    for dev in "${candidates[@]}"; do
        [[ -b $dev ]] || continue
        if mount "$dev" "$mnt" 2>/dev/null; then
            if [[ -d "$mnt/etc/netplan" ]]; then mounted=$dev; break; fi
            umount "$mnt" 2>/dev/null || true
        fi
    done

    # Ubuntu installs commonly keep the root filesystem on an LVM volume
    if [[ -z $mounted ]] && command -v pvs >/dev/null 2>&1; then
        while read -r vg; do
            [[ -n $vg ]] || continue
            vgchange -ay "$vg" >/dev/null 2>&1 || true
            while read -r lv; do
                [[ -n $lv && -b $lv ]] || continue
                if mount "$lv" "$mnt" 2>/dev/null; then
                    if [[ -d "$mnt/etc/netplan" ]]; then mounted=$lv; break 2; fi
                    umount "$mnt" 2>/dev/null || true
                fi
            done < <(lvs --noheadings -o lv_path "$vg" 2>/dev/null | awk '{ print $1 }')
        done < <(pvs --noheadings -o pv_name,vg_name 2>/dev/null \
                 | awk -v p="$nbd" 'index($1, p) == 1 { print $2 }' | sort -u)
    fi

    if [[ -z $mounted ]]; then
        warn "No filesystem containing /etc/netplan was found inside $(basename "$img")."
        qemu-nbd --disconnect "$nbd" >/dev/null 2>&1 || true
        return 1
    fi

    ver=$(awk -F= '/^VERSION_ID=/ { gsub(/"/, "", $2); print $2 }' "$mnt/etc/os-release" 2>/dev/null || true)
    [[ -n $ver ]] && major=${ver%%.*}

    local yml="$mnt/etc/netplan/90_gns3vm_static_netcfg.yaml"
    {
        printf '# Written by proxmox-gns3-deploy.sh before first boot\n'
        printf 'network:\n  version: 2\n  renderer: networkd\n  ethernets:\n    eth0:\n'
        printf '      dhcp4: no\n      addresses: [%s]\n' "$STATIC_IP"
        if (( major >= 22 )); then
            printf '      routes:\n        - to: default\n          via: %s\n' "$GATEWAY"
        else
            printf '      gateway4: %s\n' "$GATEWAY"
        fi
        if [[ -n $DNS_SERVERS ]]; then
            printf '      nameservers:\n        addresses: [%s]\n' "$DNS_SERVERS"
        fi
    } > "$yml"
    chown 0:0 "$yml" 2>/dev/null || true
    chmod 600 "$yml"

    sync
    if umount "$mnt"; then
        log "Static netplan written into $(basename "$mounted")"
        rc=0
    else
        warn "Could not unmount $mnt cleanly."
    fi
    qemu-nbd --disconnect "$nbd" >/dev/null 2>&1 || true
    return $rc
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
    "Static IPv4 (written into the OS disk before first boot - no DHCP needed)"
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
    net_desc="Static ${STATIC_IP} via ${GATEWAY} (written into the OS disk)"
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

### --------------------- STATIC IP: PATCH THE OS IMAGE ---------------------

if [[ $NET_MODE == static ]]; then
    ensure_cmd qemu-nbd qemu-utils
    log "Writing the static netplan configuration into $(basename "$disk1")"
    configure_static_netplan "$disk1" \
        || die "Could not write the static netplan configuration into the image."
fi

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
