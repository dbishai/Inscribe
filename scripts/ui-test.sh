#!/bin/sh
# Runs the UI tests: the real app, in a Debug build.
#
# - UITests/WriteFlowUITests.swift writes an image to a disk through the app's own window, and
#   this script then checks byte for byte that the image is on the disk.
# - UITests/UpdateUITests.swift drives the update checks, with GitHub's answer faked by the
#   app (App/UITestUpdates.swift), so nothing is fetched.
#
#   scripts/ui-test.sh
#
# The disk is a file attached as a raw disk. The app sees it as a USB stick called
# "Inscribe Test Stick" and no other disk (see App/UITestDrive.swift), so no real drive can
# be written. Because the disk is backed by a file, what the app wrote is still there after
# it ejects the disk.
#
# On a Mac of your own, the first run may ask to allow UI automation.
set -eu
cd "$(dirname "$0")/.."

WORK="$(mktemp -d "${TMPDIR:-/tmp}/inscribe-ui-test.XXXXXX")"
IMAGE="$WORK/Inscribe UI Test.iso"
BACKING="$WORK/drive.img"
DISK=""
# Kept only when the test fails: screenshots, a screen recording and the app's UI. On your
# own Mac these show the Open panel, and so the names of files in your folders.
RESULTS=".build/UITests.xcresult"
rm -rf "$RESULTS"

cleanup() {
    if [ -n "$DISK" ] && diskutil info "$DISK" >/dev/null 2>&1; then
        diskutil eject force "$DISK" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# patch FILE OFFSET BYTES: writes the printf-escaped BYTES at OFFSET.
patch() { printf "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null; }

# A 6 MB bootable ISO, as far as Inscribe can tell: random data with an MBR boot signature
# and an ISO 9660 volume descriptor. Its size isn't a multiple of a block, so the last,
# partial block is written too.
dd if=/dev/urandom of="$IMAGE" bs=1024 count=6144 2>/dev/null
printf '7' >> "$IMAGE"
dd if=/dev/zero of="$IMAGE" bs=446 count=1 conv=notrunc 2>/dev/null  # No compression magic.
patch "$IMAGE" 510 '\125\252'
patch "$IMAGE" 32768 '\001CD001'
patch "$IMAGE" 32808 'INSCRIBE_UI_TEST                '

# A 16 MB drive, full of 0xEE so that nothing written can pass for what was already there.
dd if=/dev/zero bs=1048576 count=16 2>/dev/null | LC_ALL=C tr '\000' '\356' > "$BACKING"
DISK="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$BACKING" | awk 'NR == 1 { print $1 }')"
DISK="${DISK#/dev/}"
case "$DISK" in
    disk[0-9]*) echo "Attached the test drive as $DISK" ;;
    *) echo "error: couldn't attach the test drive" >&2; exit 1 ;;
esac

# TEST_RUNNER_ variables reach the test without the prefix.
TEST_RUNNER_INSCRIBE_UI_TEST_DRIVE="$DISK" \
TEST_RUNNER_INSCRIBE_UI_TEST_IMAGE="$IMAGE" \
xcodebuild test \
    -project Inscribe.xcodeproj -scheme Inscribe -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath .build/xcode-ui-tests \
    -resultBundlePath "$WORK/UITests.xcresult" \
    -only-testing:InscribeUITests \
    -quiet || {
    status=$?
    mkdir -p .build
    cp -R "$WORK/UITests.xcresult" "$RESULTS" 2>/dev/null &&
        echo "Test results, with screenshots: $RESULTS" >&2
    exit "$status"
}

# The app ejects the drive when it's done; the test waited for that. Make sure, then compare.
if diskutil info "$DISK" >/dev/null 2>&1; then
    echo "error: the app didn't eject $DISK" >&2
    exit 1
fi
DISK=""
size="$(stat -f %z "$IMAGE")"
if ! head -c "$size" "$BACKING" | cmp -s - "$IMAGE"; then
    echo "error: the drive doesn't hold the image" >&2
    exit 1
fi
# Inscribe writes whole blocks, padding the last with zeros; past that, the drive is untouched.
padded=$(( (size + 511) / 512 * 512 ))
if [ "$(tail -c +$((size + 1)) "$BACKING" | head -c $((padded - size)) | LC_ALL=C tr -d '\000' | wc -c)" -ne 0 ]; then
    echo "error: the end of the last block isn't zeros" >&2
    exit 1
fi
if [ "$(tail -c +$((padded + 1)) "$BACKING" | LC_ALL=C tr -d '\356' | wc -c)" -ne 0 ]; then
    echo "error: the app wrote past the end of the image" >&2
    exit 1
fi
echo "The drive holds the image, byte for byte, and nothing past it."
