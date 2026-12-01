#!/bin/bash

# DriveTest SMART Self-Test
# Usage: ./smarttest.sh <short|long> /dev/disk/by-id/<drive-id>

set -o pipefail

TEST_TYPE="$1"
DEVICE_ID="$2"
POLL_SECONDS=10

# Require a valid test type and a persistent by-id path
if [[ "$TEST_TYPE" != "short" && "$TEST_TYPE" != "long" ]] ||
   [[ "$DEVICE_ID" != /dev/disk/by-id/* ]]; then
    echo "Usage: $0 <short|long> /dev/disk/by-id/<drive-id>"
    echo
    echo "Available drives:"
    for link in /dev/disk/by-id/*; do
        [[ -b "$link" && "$link" != *-part* ]] || continue
        [[ $(lsblk -dn -o TYPE "$link" | xargs) == "disk" ]] || continue
        echo "  $link -> $(readlink -f "$link")"
    done
    exit 1
fi

# Check that the device exists and is a whole disk
if [[ ! -b "$DEVICE_ID" ]]; then
    echo "ERROR: $DEVICE_ID does not exist."
    exit 1
fi

if [[ $(lsblk -dn -o TYPE "$DEVICE_ID" | xargs) != "disk" ]]; then
    echo "ERROR: $DEVICE_ID is not a whole disk."
    exit 1
fi

# Retrieve drive information
DEVICE=$(readlink -f -- "$DEVICE_ID")
MODEL=$(lsblk -dn -o MODEL "$DEVICE_ID" | xargs)
SERIAL=$(lsblk -dn -o SERIAL "$DEVICE_ID" | xargs)
SIZE=$(lsblk -dn -o SIZE "$DEVICE_ID" | xargs)

echo "======================================"
echo "       DriveTest SMART Self-Test"
echo "======================================"
echo "Drive ID:     $DEVICE_ID"
echo "Device:       $DEVICE"
echo "Model:        $MODEL"
echo "Serial:       $SERIAL"
echo "Capacity:     $SIZE"
echo "Test type:    $TEST_TYPE"
echo "======================================"
echo

read -r -p "Test this drive? [y/N] " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
fi

sudo -v || exit 1

# Start the self-test (smartctl is given the by-id path every time)
if ! sudo smartctl -t "$TEST_TYPE" "$DEVICE_ID"; then
    echo "ERROR: smartctl reported a problem starting the test."
    exit 1
fi

echo
echo "Waiting for the test to finish."
echo "Ctrl+C stops monitoring only. To abort the test, run:"
echo "  sudo smartctl -X $DEVICE_ID"
echo

# Poll until the drive no longer reports a test in progress.
# -c shows ATA progress; -l selftest covers NVMe and SAS.
while true; do
    sleep "$POLL_SECONDS"

    STATUS=$(sudo smartctl -c -l selftest "$DEVICE_ID" 2>&1)
    RC=$?

    # Exit bits 0 and 1: bad command line, or the device could not be opened
    if (( RC & 3 )); then
        echo "$STATUS"
        echo "ERROR: Could not read test status. Completion is NOT confirmed."
        exit 1
    fi

    # NVMe says "No self-test in progress" when idle, so filter that out
    if ! grep -vi "no self-test in progress" <<< "$STATUS" |
         grep -Ei "self[- ]test (routine )?in progress" > /dev/null; then
        break
    fi

    date +"--- %H:%M:%S ---"
    grep -Ei "execution status:|remaining|self-test status:|in progress" <<< "$STATUS"
done

# Create report directory
REPORT_DIR="$HOME/DriveTest/SMART"
mkdir -p "$REPORT_DIR" || exit 1

DATE=$(date +"%Y-%m-%d_%H-%M-%S")
SAFE_SERIAL=${SERIAL:-unknown}
SAFE_SERIAL=${SAFE_SERIAL//[^A-Za-z0-9._-]/_}
REPORT="$REPORT_DIR/${SAFE_SERIAL}_${TEST_TYPE}_${DATE}.txt"

# Full report (-a already includes the -A attribute table)
{
    echo "DriveTest SMART Report"
    echo "Date:         $(date)"
    echo "Drive ID:     $DEVICE_ID"
    echo "Test type:    $TEST_TYPE"
    echo
    sudo smartctl -a "$DEVICE_ID"
    RC=$?
    echo
    echo "smartctl exit status: $RC"
} 2>&1 | tee "$REPORT"

echo
echo "======================================"
echo "Monitoring finished. This does NOT mean the drive passed."
echo "Check the newest self-test log entry and the health result."
echo "Report saved to:"
echo "$REPORT"
echo "======================================"
