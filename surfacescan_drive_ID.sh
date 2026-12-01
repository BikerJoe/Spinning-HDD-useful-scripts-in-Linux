#!/bin/bash

# DriveTest - Full Surface Scan
# Usage: ./surfacescan.sh <read|write> /dev/disk/by-id/<drive-id>
#   read  = read-only scan
#   write = DESTRUCTIVE write+verify test. ERASES THE ENTIRE DRIVE.

set -o pipefail
PATH="$PATH:/usr/sbin:/sbin"

MODE="$1"
DEVICE_ID="$2"
BLOCK_SIZE="4096"
BLOCKS_AT_ONCE="65536"

# Require an explicit mode and a persistent by-id path
if [[ "$MODE" != "read" && "$MODE" != "write" ]] ||
   [[ "$DEVICE_ID" != /dev/disk/by-id/* ]]; then
    echo "Usage: $0 <read|write> /dev/disk/by-id/<drive-id>"
    echo "  read   Read-only surface scan"
    echo "  write  DESTRUCTIVE: erases ALL data on the drive"
    echo
    echo "Available drives:"
    for link in /dev/disk/by-id/*; do
        [[ -b "$link" && "$link" != *-part* ]] || continue
        [[ $(lsblk -dn -o TYPE "$link" | xargs) == "disk" ]] || continue
        echo "  $link -> $(readlink -f "$link")"
    done
    exit 1
fi

# Confirm device exists and is a whole disk
if [[ ! -b "$DEVICE_ID" ]]; then
    echo "ERROR: $DEVICE_ID does not exist."
    exit 1
fi

if [[ $(lsblk -dn -o TYPE "$DEVICE_ID" | xargs) != "disk" ]]; then
    echo "ERROR: $DEVICE_ID is not a whole disk."
    exit 1
fi

# Refuse a drive that is in use. If a check cannot run, stop.
check_not_in_use() {
    local mounts types swaps swap parts

    if ! mounts=$(lsblk -nr -o MOUNTPOINT "$DEVICE_ID") ||
       ! types=$(lsblk -nr -o TYPE "$DEVICE_ID") ||
       ! parts=$(lsblk -nrp -o NAME "$DEVICE_ID") ||
       ! swaps=$(swapon --noheadings --raw --show=NAME); then
        echo "ERROR: Could not check whether the drive is in use."
        exit 1
    fi

    if grep -q '[^[:space:]]' <<< "$mounts"; then
        echo "ERROR: The drive has a mounted filesystem or active swap."
        lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT "$DEVICE_ID"
        exit 1
    fi

    for swap in $swaps; do
        if grep -Fxq -- "$(readlink -f -- "$swap")" <<< "$parts"; then
            echo "ERROR: $swap on this drive is active swap."
            exit 1
        fi
    done

    # Anything besides the disk and its partitions: LVM, RAID, LUKS, etc.
    if grep -Evq '^(disk|part)$' <<< "$types"; then
        echo "ERROR: The drive is part of an active LVM, RAID, or encrypted volume."
        lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT "$DEVICE_ID"
        exit 1
    fi
}

check_not_in_use

# Confirm badblocks is available
BADBLOCKS_BIN="/usr/sbin/badblocks"
if [[ ! -x "$BADBLOCKS_BIN" ]]; then
    echo "ERROR: badblocks is not installed."
    exit 1
fi

# Retrieve drive information
DEVICE=$(readlink -f -- "$DEVICE_ID")
MODEL=$(lsblk -dn -o MODEL "$DEVICE_ID" | xargs)
SERIAL=$(lsblk -dn -o SERIAL "$DEVICE_ID" | xargs)
SIZE=$(lsblk -dn -o SIZE "$DEVICE_ID" | xargs)

if [[ "$MODE" == "write" ]]; then
    TEST_NAME="DESTRUCTIVE write+verify scan"
    MODE_FLAG=(-w)
else
    TEST_NAME="Full read-only scan"
    MODE_FLAG=()
fi

echo "======================================"
echo "       DriveTest Surface Scan"
echo "======================================"
echo "Drive ID:     $DEVICE_ID"
echo "Device:       $DEVICE"
echo "Model:        $MODEL"
echo "Serial:       $SERIAL"
echo "Capacity:     $SIZE"
echo "Test:         $TEST_NAME"
echo "Block size:   $BLOCK_SIZE bytes"
echo "======================================"
echo
echo "Current contents:"
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL "$DEVICE_ID"
echo

# Confirm. Write mode requires typing the serial number.
if [[ "$MODE" == "write" ]]; then
    if [[ -z "$SERIAL" ]]; then
        echo "ERROR: No serial number reported. Write mode is not allowed."
        exit 1
    fi

    echo "!!! WARNING !!!"
    echo "This ERASES ALL DATA AND PARTITIONS on this drive. There is no undo."
    echo "Stopping partway does NOT restore anything."
    echo
    read -r -p "To continue, type exactly 'ERASE $SERIAL': " CONFIRM
    if [[ "$CONFIRM" != "ERASE $SERIAL" ]]; then
        echo "Confirmation did not match. Nothing was written."
        exit 1
    fi
else
    read -r -p "Scan this drive? [y/N] " CONFIRM
    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        exit 0
    fi
fi

# Request sudo credentials before starting
sudo -v || exit 1

# Check again, in case something changed while waiting at a prompt
if [[ $(readlink -f -- "$DEVICE_ID") != "$DEVICE" ]] ||
   [[ $(lsblk -dn -o SERIAL "$DEVICE_ID" | xargs) != "$SERIAL" ]]; then
    echo "ERROR: The drive changed. Run the script again."
    exit 1
fi
check_not_in_use

REPORT_DIR="$HOME/DriveTest/Surface"
mkdir -p "$REPORT_DIR" || exit 1

DATE=$(date +"%Y-%m-%d_%H-%M-%S")
SAFE_SERIAL=${SERIAL:-unknown}
SAFE_SERIAL=${SAFE_SERIAL//[^A-Za-z0-9._-]/_}
PREFIX="$REPORT_DIR/${SAFE_SERIAL}_${DATE}_${MODE}"

LOG="${PREFIX}_scan.log"
BAD_BLOCKS="${PREFIX}_badblocks.txt"
SUMMARY="${PREFIX}_summary.txt"

: > "$BAD_BLOCKS" || exit 1

# Keep running after Ctrl+C so a summary can still be written
INTERRUPTED=0
trap 'INTERRUPTED=1' INT

START_TIME=$(date +%s)
echo
echo "Starting scan at $(date)"
echo

# Never add -f: it overrides badblocks' own in-use protection.
sudo "$BADBLOCKS_BIN" \
    "${MODE_FLAG[@]}" \
    -sv \
    -b "$BLOCK_SIZE" \
    -c "$BLOCKS_AT_ONCE" \
    -o "$BAD_BLOCKS" \
    "$DEVICE_ID" 2>&1 | tee -i "$LOG"

SCAN_STATUS=$?
trap - INT

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))
BAD_COUNT=$(wc -l < "$BAD_BLOCKS")

if (( INTERRUPTED )) || grep -aq "Interrupted at block" "$LOG"; then
    RESULT="INCOMPLETE - Scan was interrupted"
elif [[ "$SCAN_STATUS" -ne 0 ]]; then
    RESULT="INCOMPLETE OR ERROR - Check scan log"
elif [[ "$BAD_COUNT" -gt 0 ]]; then
    RESULT="WARNING - Bad blocks reported"
else
    RESULT="PASS - No bad blocks reported"
fi

if [[ "$BAD_COUNT" -gt 0 && "$RESULT" != WARNING* ]]; then
    RESULT="$RESULT (WARNING: bad blocks were also reported)"
fi

{
    echo "======================================"
    echo "       SURFACE SCAN SUMMARY"
    echo "======================================"
    echo "Date:         $(date)"
    echo "Drive ID:     $DEVICE_ID"
    echo "Device:       $DEVICE"
    echo "Model:        $MODEL"
    echo "Serial:       $SERIAL"
    echo "Capacity:     $SIZE"
    echo "Test:         $TEST_NAME"
    echo "Block size:   $BLOCK_SIZE bytes"
    echo "Bad blocks:   $BAD_COUNT"
    echo "Exit status:  $SCAN_STATUS"
    echo "Duration:     $((DURATION / 3600))h $(((DURATION % 3600) / 60))m $((DURATION % 60))s"
    echo
    echo "RESULT: $RESULT"
    echo
    echo "Scan log:     $LOG"
    echo "Bad blocks:   $BAD_BLOCKS"
    echo "======================================"
} | tee "$SUMMARY"

[[ "$RESULT" == PASS* ]]
