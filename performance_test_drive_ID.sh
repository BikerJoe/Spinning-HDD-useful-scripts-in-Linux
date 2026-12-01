#!/bin/bash

# DriveTest Performance Benchmark
# Read-only sequential performance test
# Usage: ./drivetest.sh /dev/disk/by-id/<drive-id>

set -o pipefail

DEVICE_ID="$1"
TEST_SIZE="20G"
TEST_TIME="120"

# Require a persistent by-id path
if [[ "$DEVICE_ID" != /dev/disk/by-id/* ]]; then
    echo "Usage: $0 /dev/disk/by-id/<drive-id>"
    echo
    echo "Available drives:"
    for link in /dev/disk/by-id/*; do
        [[ -b "$link" && "$link" != *-part* ]] || continue
        [[ $(lsblk -dn -o TYPE "$link" | xargs) == "disk" ]] || continue
        echo "  $link -> $(readlink -f "$link")"
    done
    exit 1
fi

# Check that the device exists
if [[ ! -b "$DEVICE_ID" ]]; then
    echo "ERROR: $DEVICE_ID does not exist."
    exit 1
fi

# Get any sudo password prompt out of the way before resolving the path
sudo -v || exit 1

# Resolve to the current kernel name (e.g. /dev/sda)
DEVICE=$(readlink -f -- "$DEVICE_ID")

# Make sure it is a whole disk, not a partition
if [[ ! -b "$DEVICE" || $(lsblk -dn -o TYPE "$DEVICE" | xargs) != "disk" ]]; then
    echo "ERROR: $DEVICE_ID is not a whole disk."
    exit 1
fi

# Retrieve drive information
MODEL=$(lsblk -dn -o MODEL "$DEVICE" | xargs)
SERIAL=$(lsblk -dn -o SERIAL "$DEVICE" | xargs)
SIZE=$(lsblk -dn -o SIZE "$DEVICE" | xargs)

# Display drive information and confirm
echo "======================================"
echo "       DriveTest Performance Test"
echo "======================================"
echo "Drive ID:     $DEVICE_ID"
echo "Device:       $DEVICE"
echo "Model:        $MODEL"
echo "Serial:       $SERIAL"
echo "Capacity:     $SIZE"
echo "Test type:    Sequential Read"
echo "Test region:  $TEST_SIZE"
echo "Run time:     ${TEST_TIME}s"
echo "======================================"
echo

read -r -p "Test this drive? [y/N] " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
fi

# Refresh sudo, then check the ID still points to the same device
sudo -v || exit 1
if [[ $(readlink -f -- "$DEVICE_ID") != "$DEVICE" ]]; then
    echo "ERROR: The drive's device name changed. Run the script again."
    exit 1
fi

# Create report directory
REPORT_DIR="$HOME/DriveTest/Performance"
mkdir -p "$REPORT_DIR" || exit 1

DATE=$(date +"%Y-%m-%d_%H-%M-%S")
SAFE_SERIAL=${SERIAL:-unknown}
SAFE_SERIAL=${SAFE_SERIAL//[^A-Za-z0-9._-]/_}
REPORT="$REPORT_DIR/${SAFE_SERIAL}_${DATE}.txt"

# Record benchmark information and results
{
    echo "DriveTest Performance Report"
    echo "Date:         $(date)"
    echo "Drive ID:     $DEVICE_ID"
    echo "Device:       $DEVICE"
    echo "Model:        $MODEL"
    echo "Serial:       $SERIAL"
    echo "Capacity:     $SIZE"
    echo "Test type:    Sequential Read"
    echo "Test region:  $TEST_SIZE"
    echo "Run time:     ${TEST_TIME}s"
    echo
    echo "========== FIO RESULTS =========="
} | tee "$REPORT"

# Run read-only benchmark
# The resolved path is used because fio treats ":" in --filename as a
# separator, and some by-id names (especially USB) contain colons.
if ! sudo fio \
    --name="Sequential-Read" \
    --filename="$DEVICE" \
    --readonly \
    --rw=read \
    --bs=1M \
    --ioengine=libaio \
    --iodepth=4 \
    --direct=1 \
    --size="$TEST_SIZE" \
    --runtime="$TEST_TIME" \
    --time_based \
    --group_reporting \
    --eta=always 2>&1 | tee -a "$REPORT"; then
    echo "ERROR: Test failed. See $REPORT"
    exit 1
fi

echo
echo "======================================"
echo "Test complete."
echo "Report saved to:"
echo "$REPORT"
echo "======================================"
