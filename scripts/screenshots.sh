#!/bin/bash
# Captures raw app screens from the DEBUG demo mode, which uses made-up data.
# `mise run screenshots` runs this, then adds the captions.
#
#   scripts/screenshots.sh               raw screens -> build/store-raw (not committed)
#   scripts/screenshots.sh --check DIR   layout checks -> DIR (don't commit these)
#
# Every run creates its own simulators and deletes them when it exits. Yours are
# never touched, and other builds using the same bundle id can't interfere.
# Sizes: https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE=ca.straybits.snapsiphon
DEVICE_TYPE=com.apple.CoreSimulator.SimDeviceType
OUTPUT=build/store-raw
MODE=store
if [ "${1:-}" = "--check" ]; then
  MODE=check
  OUTPUT="${2:?usage: screenshots.sh --check DIR}"
fi

WORK=$(mktemp -d)
CREATED=""
cleanup() {
  for udid in $CREATED; do
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

# `heavy` caps CPU use on Jeff's machines. Run directly where it isn't installed.
LIMIT=""
if command -v heavy >/dev/null; then LIMIT=heavy; fi

xcodegen generate --quiet   # An old project would leave out newly added files.
# Ad-hoc signed, because the simulator keychain rejects unsigned apps and the
# Encryption screen reads its keys from there.
$LIMIT xcodebuild -project SnapSiphon.xcodeproj -scheme SnapSiphon -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$WORK/build" \
  -quiet build CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
APP="$WORK/build/Build/Products/Debug-iphonesimulator/SnapSiphon.app"

# boot NAME DEVICE_TYPE TEXT_SIZE -> sets UDID
boot() {
  UDID=$(xcrun simctl create "SnapSiphon shots $1" "$DEVICE_TYPE.$2")
  CREATED="$CREATED $UDID"
  xcrun simctl bootstatus "$UDID" -b >/dev/null
  xcrun simctl ui "$UDID" appearance dark
  xcrun simctl ui "$UDID" content_size "$3"
  xcrun simctl status_bar "$UDID" override --time 9:41 --dataNetwork wifi \
    --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 \
    --batteryState charged --batteryLevel 100
  xcrun simctl install "$UDID" "$APP"
  # A new simulator shows an "Apple Intelligence" banner about a minute after it
  # boots. Let it come and go before capturing. Check every image anyway.
  sleep 90
}

# shot FILE DEMO_STATE SCREEN [SCROLL: 0 top to 1 bottom]
shot() {
  xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
  SIMCTL_CHILD_SNAPSIPHON_DEMO="$2" SIMCTL_CHILD_SNAPSIPHON_DEMO_SCREEN="$3" \
  SIMCTL_CHILD_SNAPSIPHON_DEMO_SCROLL="${4:-}" \
    xcrun simctl launch "$UDID" "$BUNDLE" >/dev/null
  sleep 5   # launch animation and first layout
  mkdir -p "$(dirname "$1")"
  xcrun simctl io "$UDID" screenshot --type=png --mask=ignored "$1" >/dev/null 2>&1
  echo "captured $1"
}

if [ "$MODE" = store ]; then
  # Apple requires the medium Dynamic Island display (6.3-inch) and takes the
  # large one (6.9-inch) for bigger iPhones, so these are the only two we need.
  rm -rf "$OUTPUT"
  for target in "6.9:iPhone-17-Pro-Max" "6.3:iPhone-17-Pro"; do
    name=${target%%:*}
    boot "$name" "${target#*:}" large
    # The names and their order match fastlane/captions.json.
    shot "$OUTPUT/$name/01-backed-up.png" complete backup
    shot "$OUTPUT/$name/02-uploading.png" uploading backup
    shot "$OUTPUT/$name/03-restore-script.png" complete restore
    shot "$OUTPUT/$name/04-keys.png" complete keys
    shot "$OUTPUT/$name/05-storage.png" complete storage
    shot "$OUTPUT/$name/06-settings.png" complete settings
  done
else
  for target in "small-default:iPhone-SE-3rd-generation:large" \
                "small-largest:iPhone-SE-3rd-generation:accessibility-extra-extra-extra-large" \
                "big-largest:iPhone-17-Pro-Max:accessibility-extra-extra-extra-large"; do
    IFS=: read -r name device size <<< "$target"
    boot "$name" "$device" "$size"
    for view in ready:backup:0 ready:backup:1 uploading:backup:0 uploading:backup:1 \
                setup:setup:0 setup:setup:1 complete:activity:0 \
                complete:keys:0.4 complete:keys:1 complete:storage:0.4 complete:storage:1 \
                complete:settings:0 complete:settings:0.15 complete:settings:0.3 \
                complete:settings:0.5 complete:settings:0.7 complete:settings:0.9 \
                complete:help:0; do
      IFS=: read -r state screen scroll <<< "$view"
      shot "$OUTPUT/$name/$state-$screen-$scroll.png" "$state" "$screen" "$scroll"
    done
    shot "$OUTPUT/$name/hidden-backup-0.png" hidden backup 0
  done
  # The larger ordinary sizes keep the dashboard's one-screen layout, so it has
  # the least room there.
  for target in "small-xxxl:iPhone-SE-3rd-generation:extra-extra-extra-large" \
                "medium-default:iPhone-17-Pro:large" \
                "medium-xl:iPhone-17-Pro:extra-large" \
                "medium-xxl:iPhone-17-Pro:extra-extra-large" \
                "medium-xxxl:iPhone-17-Pro:extra-extra-extra-large" \
                "big-xxxl:iPhone-17-Pro-Max:extra-extra-extra-large"; do
    IFS=: read -r name device size <<< "$target"
    boot "$name" "$device" "$size"
    for state in hidden ready uploading; do
      shot "$OUTPUT/$name/$state-backup-0.png" "$state" backup 0
    done
  done
fi
