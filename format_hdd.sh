#!/usr/bin/env bash
# format-hdd.sh - pick a drive by ID, ERASE it, format, mount and show details.
set -euo pipefail

R=$'\e[1;31m' G=$'\e[1;32m' Y=$'\e[1;33m' C=$'\e[1;36m' N=$'\e[0m'
die()  { echo "${R}ERROR:${N} $*" >&2; exit 1; }
head_() { echo; echo "${C}=== $* ===${N}"; }

[[ $EUID -eq 0 ]] || exec sudo bash "$0" "$@"

for cmd in lsblk blkid wipefs sfdisk blockdev udevadm mount findmnt readlink; do
    command -v "$cmd" >/dev/null || die "Missing command: $cmd"
done

# Returns a reason if the disk must not be touched. Fails closed.
unsafe_reason() {
    local dev=$1 mounts types fstypes
    mounts=$(lsblk -nro MOUNTPOINTS "$dev") || { echo "cannot check mounts"; return; }
    types=$(lsblk -nro TYPE "$dev")         || { echo "cannot check layout"; return; }
    fstypes=$(lsblk -nro FSTYPE "$dev")     || { echo "cannot check filesystems"; return; }
    if grep -q '[^[:space:]]' <<<"$mounts"; then
        echo "mounted or used as swap"
    elif grep -qvE '^(disk|part)$' <<<"$types"; then
        echo "has active RAID/LVM/encrypted devices"
    elif grep -qE '^(zfs_member|linux_raid_member|LVM2_member)$' <<<"$fstypes"; then
        echo "belongs to ZFS/RAID/LVM"
    elif [[ $(blockdev --getro "$dev") != 0 ]]; then
        echo "read-only"
    fi
}

# ---- 1. Choose a drive ----
head_ "Drives by ID"
ids=()
declare -A seen
shopt -s nullglob
# Prefer readable ata/nvme/usb/scsi names over wwn names
for link in /dev/disk/by-id/{ata,nvme,usb,scsi,wwn}-*; do
    [[ $link =~ -part[0-9]+$ ]] && continue
    dev=$(readlink -f "$link")
    [[ $(lsblk -dnro TYPE "$dev") == disk ]] || continue
    [[ -n ${seen[$dev]:-} ]] && continue
    seen[$dev]=1

    reason=$(unsafe_reason "$dev")
    size=$(lsblk -dno SIZE "$dev" | xargs)
    model=$(lsblk -dno MODEL "$dev" | xargs)
    rota=$(lsblk -dno ROTA "$dev" | xargs)
    kind="SSD/flash"; [[ $rota == 1 ]] && kind="HDD"
    info="$dev  $size  $kind  $model"

    if [[ -n $reason ]]; then
        echo "  ${R}[blocked]${N} $info ($reason)"
        echo "            ${link##*/}"
    else
        ids+=("$link")
        echo "  ${G}[${#ids[@]}]${N} $info"
        echo "            ${link##*/}"
    fi
done
(( ${#ids[@]} )) || die "No eligible drives found."

echo
read -rp "Drive number (q to quit): " n
[[ $n == q ]] && exit 0
[[ $n =~ ^[1-9][0-9]*$ ]] && (( n <= ${#ids[@]} )) || die "Invalid choice."
ID=${ids[n-1]}
DISK=$(readlink -f "$ID")

head_ "Current contents of the selected drive"
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,SERIAL,MODEL "$DISK"

# ---- 2. Options ----
head_ "Filesystem"
echo "  1) ext4   (Linux only, recommended)"
echo "  2) xfs    (Linux, good for large files)"
echo "  3) exfat  (Linux, Windows, macOS)"
echo "  4) ntfs   (mainly Windows)"
read -rp "Choice [1]: " f
case ${f:-1} in
    1) FS=ext4;  MAX=16 ;;
    2) FS=xfs;   MAX=12 ;;
    3) FS=exfat; MAX=11 ;;
    4) FS=ntfs;  MAX=32 ;;
    *) die "Invalid choice." ;;
esac
command -v "mkfs.$FS" >/dev/null || die "mkfs.$FS is not installed. Nothing was changed."

read -rp "Label [data]: " LABEL
LABEL=${LABEL:-data}
[[ $LABEL =~ ^[A-Za-z0-9_-]+$ ]] && (( ${#LABEL} <= MAX )) ||
    die "Use letters, numbers, _ or - (max $MAX characters)."

read -rp "Mount point [/mnt/$LABEL]: " MP
MP=${MP:-/mnt/$LABEL}
[[ $MP =~ ^/(mnt|media)/[A-Za-z0-9_/-]+$ ]] || die "Mount point must be under /mnt or /media."
findmnt -M "$MP" >/dev/null && die "$MP is already a mount point."
[[ -d $MP && -n $(ls -A "$MP") ]] && die "$MP is not empty."
[[ -e $MP && ! -d $MP ]] && die "$MP exists and is not a directory."

# ---- 3. Confirm ----
head_ "FINAL WARNING"
echo "${R}ALL DATA on this drive will be lost:${N}"
echo "  ID:     ${ID##*/}"
echo "  Device: $DISK"
echo "  Format: $FS, label '$LABEL', mounted at $MP"
echo
read -rp "${Y}Type ERASE to continue:${N} " ok
[[ $ok == ERASE ]] || die "Cancelled. Nothing was changed."

# Re-check in case something changed while waiting at the prompts
[[ $(readlink -f "$ID") == "$DISK" ]] || die "Drive ID changed. Nothing was erased."
reason=$(unsafe_reason "$DISK")
[[ -z $reason ]] || die "Drive is now unsafe: $reason"

# ---- 4. Partition and format ----
head_ "Wiping old signatures"
# No --force: wipefs should refuse devices that are in use
while read -r part type; do
    if [[ $type == part ]]; then wipefs -a "$part"; fi
done < <(lsblk -pnro NAME,TYPE "$DISK")
wipefs -a "$DISK"

head_ "Creating GPT partition table"
case $FS in
    ext4|xfs) PTYPE=L ;;
    *)        PTYPE=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 ;;  # Microsoft basic data
esac
printf 'label: gpt\ntype=%s\n' "$PTYPE" | sfdisk --wipe always --wipe-partitions always "$DISK"
blockdev --rereadpt "$DISK" || true
udevadm settle

PART="${ID}-part1"
for _ in {1..20}; do [[ -b $PART ]] && break; sleep 0.5; done
[[ -b $PART ]] || die "New partition did not appear: $PART"
[[ $(lsblk -no PKNAME "$(readlink -f "$PART")" | xargs) == "${DISK##*/}" ]] ||
    die "Partition does not belong to the selected drive."

head_ "Formatting as $FS"
case $FS in
    ext4)  mkfs.ext4 -F -L "$LABEL" "$PART" ;;
    xfs)   mkfs.xfs -f -L "$LABEL" "$PART" ;;
    exfat) mkfs.exfat -L "$LABEL" "$PART" ;;
    ntfs)  mkfs.ntfs -Q -L "$LABEL" "$PART" ;;
esac
udevadm settle

# ---- 5. Mount ----
head_ "Mounting"
mkdir -p "$MP"
uid=${SUDO_UID:-0} gid=${SUDO_GID:-0}
case $FS in
    exfat|ntfs) mount -o "uid=$uid,gid=$gid" "$PART" "$MP" ;;
    *)          mount "$PART" "$MP"
                chown "$uid:$gid" "$MP" ;;  # lets your user write to it
esac
echo "${G}Mounted at $MP${N}"

# ---- 6. Report (a failure here shouldn't stop the report) ----
set +e
head_ "Contents of $MP"
ls -lah --color=auto "$MP"

head_ "Space"
df -hT "$MP"
df -i "$MP"

head_ "Drive and partition layout"
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINTS "$DISK"
lsblk -d -o NAME,MODEL,SERIAL,SIZE,ROTA,TRAN "$DISK"

head_ "IDs"
echo "Drive:     $ID"
echo "Partition: $PART"
blkid "$(readlink -f "$PART")"

head_ "SMART health"
if command -v smartctl >/dev/null; then
    smartctl -i -H -A "$DISK" || echo "${Y}Check the SMART output above (some USB adapters need '-d sat').${N}"
else
    echo "Install smartmontools to see health information."
fi

echo
echo "${G}Done.${N} This mount will not persist after reboot."
echo "To unmount: sudo umount $MP"
