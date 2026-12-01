#!/usr/bin/env bash
#
# mount_slot_hdd.sh - temporarily mount a drive, chosen by /dev/disk/by-id,
# then show its space usage and directory structure.
#
# Usage:
#   ./mount_slot_hdd.sh                  pick from a menu
#   ./mount_slot_hdd.sh <drive-id>       mount that ID directly
#   ./mount_slot_hdd.sh -r [drive-id]    mount read-only
#   ./mount_slot_hdd.sh -d 3 [drive-id]  directory tree depth (default 2)
#   ./mount_slot_hdd.sh -u               unmount

set -euo pipefail

MOUNT_POINT="/mnt/slot_HDD"
BY_ID="/dev/disk/by-id"
DEPTH=2
READ_ONLY=0
UNMOUNT=0

die()   { echo "Error: $*" >&2; exit 1; }
usage() { echo "Usage: $0 [-r] [-d depth] [drive-id] | $0 -u"; }

# Re-run with sudo if needed (mounting requires root)
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$BASH" "$0" "$@"
fi

while getopts ":rud:h" opt; do
    case $opt in
        r) READ_ONLY=1 ;;
        u) UNMOUNT=1 ;;
        d) DEPTH=$OPTARG ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

[[ $DEPTH =~ ^[1-9][0-9]*$ ]] || die "Depth must be a positive number."

for cmd in lsblk blkid findmnt mountpoint mount umount df; do
    command -v "$cmd" >/dev/null || die "Required command '$cmd' not found."
done

# ---------- Unmount ----------
if (( UNMOUNT )); then
    mountpoint -q "$MOUNT_POINT" || die "Nothing is mounted at $MOUNT_POINT."
    sync
    umount "$MOUNT_POINT" || die "Unmount failed. Close anything using $MOUNT_POINT (try: sudo lsof +f -- $MOUNT_POINT)."
    rmdir "$MOUNT_POINT" 2>/dev/null || true
    echo "Unmounted $MOUNT_POINT."
    exit 0
fi

if mountpoint -q "$MOUNT_POINT"; then
    die "$MOUNT_POINT is already in use by $(findmnt -no SOURCE "$MOUNT_POINT"). Run '$0 -u' first."
fi

# Filesystem type on a device (empty if none)
fs_type() { blkid -p -s TYPE -o value "$1" 2>/dev/null || true; }

# True if the filesystem type can be mounted directly
is_mountable() {
    case $1 in
        ""|swap|crypto_LUKS|LVM2_member|linux_raid_member|zfs_member|BitLocker) return 1 ;;
        *) return 0 ;;
    esac
}

# ---------- Choose a drive ----------
select_drive() {
    local link dev type size label mounted choice i
    local -a ids=() rows=()
    local -A seen=()

    shopt -s nullglob
    local -a links=()
    # Friendly names first; wwn-/eui. aliases only used if nothing else exists
    for link in "$BY_ID"/{ata,usb,nvme,scsi,mmc,virtio}-* "$BY_ID"/wwn-*; do
        [[ $link == */nvme-eui.* ]] || links+=("$link")
    done
    shopt -u nullglob

    for link in "${links[@]}"; do
        dev=$(readlink -f "$link")
        [[ -b $dev && -z ${seen[$dev]:-} ]] || continue
        seen[$dev]=1

        type=$(fs_type "$dev")
        is_mountable "$type" || continue

        size=$(lsblk -dno SIZE "$dev" | tr -d ' ')
        label=$(blkid -p -s LABEL -o value "$dev" 2>/dev/null || true)
        mounted=$(findmnt -rno TARGET -S "$dev" | head -n1 || true)

        ids+=("${link##*/}")
        rows+=("${dev}  ${size}  ${type}  label: ${label:-none}${mounted:+  [MOUNTED at $mounted]}")
    done

    (( ${#ids[@]} )) || die "No mountable drives found in $BY_ID."

    echo "Available drives and partitions:" >&2
    echo >&2
    for i in "${!ids[@]}"; do
        printf '  %2d) %s\n      %s\n' "$((i + 1))" "${ids[i]}" "${rows[i]}" >&2
    done
    echo >&2

    while true; do
        read -rp "Select a number (q to quit): " choice || exit 1
        [[ $choice == [qQ] ]] && exit 1
        if [[ $choice =~ ^[1-9][0-9]*$ ]] && (( choice <= ${#ids[@]} )); then
            echo "${ids[choice - 1]}"
            return
        fi
        echo "Invalid selection." >&2
    done
}

if [[ $# -gt 0 ]]; then
    DRIVE_ID=${1##*/}      # accepts a bare ID or a full by-id path
else
    DRIVE_ID=$(select_drive) || exit 1
fi

ID_PATH="$BY_ID/$DRIVE_ID"
[[ -e $ID_PATH ]] || die "Drive ID not found: $DRIVE_ID"
DEVICE=$(readlink -f "$ID_PATH")
[[ -b $DEVICE ]] || die "$DEVICE is not a block device."

# If a whole-disk ID was given, find the partition to mount
if ! is_mountable "$(fs_type "$DEVICE")"; then
    candidates=()
    while read -r part; do
        [[ $part != "$DEVICE" ]] && is_mountable "$(fs_type "$part")" && candidates+=("$part")
    done < <(lsblk -lnpo NAME "$DEVICE")

    case ${#candidates[@]} in
        0) die "No directly mountable filesystem on $DRIVE_ID." ;;
        1) DEVICE=${candidates[0]} ;;
        *) echo "Multiple partitions found:"
           lsblk -o NAME,SIZE,FSTYPE,LABEL "$DEVICE"
           die "Use the '-partN' ID for the partition you want." ;;
    esac
fi

existing=$(findmnt -rno TARGET -S "$DEVICE" | head -n1 || true)
[[ -z $existing ]] || die "$DEVICE is already mounted at $existing."

# ---------- Mount ----------
mkdir -p "$MOUNT_POINT"
[[ -z $(ls -A "$MOUNT_POINT") ]] || die "$MOUNT_POINT is not empty; refusing to mount over it."

mount_opts="nosuid,nodev"
(( READ_ONLY )) && mount_opts+=",ro"

if ! mount -o "$mount_opts" "$DEVICE" "$MOUNT_POINT"; then
    rmdir "$MOUNT_POINT" 2>/dev/null || true
    die "Mount failed. Check 'dmesg | tail' for details."
fi

# ---------- Report ----------
# Physical disk behind the partition (or the device itself if unpartitioned)
parent=$(lsblk -dno PKNAME "$DEVICE" | tr -d ' ')
DISK=${parent:+/dev/$parent}
DISK=${DISK:-$DEVICE}

read -r fs_size fs_used fs_free fs_pct < <(df -h --output=size,used,avail,pcent "$MOUNT_POINT" | tail -n1)

echo
echo "==================== MOUNTED ===================="
echo "Drive ID:         $DRIVE_ID"
echo "Device:           $DEVICE"
echo "Mount point:      $MOUNT_POINT"
echo "Filesystem:       $(findmnt -no FSTYPE "$MOUNT_POINT")"
echo "Mode:             $(findmnt -no OPTIONS "$MOUNT_POINT" | cut -d, -f1)"
echo
echo "==================== SPACE ======================"
echo "Whole drive size: $(lsblk -dno SIZE "$DISK" | tr -d ' ') ($DISK)"
echo "Filesystem size:  $fs_size"
echo "Used:             $fs_used ($fs_pct)"
echo "Free:             $fs_free"
echo
echo "============ DIRECTORIES (depth $DEPTH) ============"
if command -v tree >/dev/null; then
    tree -d -L "$DEPTH" "$MOUNT_POINT" || echo "(some directories could not be read)"
else
    # Fallback when 'tree' isn't installed
    echo "$MOUNT_POINT"
    find "$MOUNT_POINT" -mindepth 1 -maxdepth "$DEPTH" -type d -printf '%P\n' \
        | LC_ALL=C sort \
        | awk -F/ '{ indent=""; for (i=1; i<NF; i++) indent = indent "    "; print indent "|-- " $NF }' \
        || echo "(some directories could not be read)"
fi
echo
echo "When finished, unmount with:  $0 -u"
