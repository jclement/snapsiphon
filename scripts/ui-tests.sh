#!/bin/bash
# Runs the XCUITest suite (SnapSiphonUITests) on two simulators of its own:
# ss-ui-small (iPhone SE 3rd generation, the smallest supported iPhone) and
# ss-ui-large (iPhone 17 Pro Max, the largest), one after the other.
# `mise run test:ui` runs this.
#
#   scripts/ui-tests.sh                     both simulators, every test
#   scripts/ui-tests.sh small|large         one simulator
#   scripts/ui-tests.sh large SetupTests    only one test class (or Class/testMethod)
#
# Nothing here contacts a real server. Storage tests use a pretend bucket on
# 127.0.0.1 (scripts/ui-test-storage.py) with a throwaway certificate authority
# that only these simulators trust. The photo library gets three generated
# images. Both simulators are deleted when this exits, and no other simulator
# is touched. Result bundles are kept in build/ui-tests (not committed).
#
# While writing tests, UITEST_KEEP=1 keeps the simulator and the build between
# runs (delete the simulator yourself afterwards: xcrun simctl delete ss-ui-large).
# UITEST_AUDIT_SURVEY=1 records every accessibility audit issue without failing,
# to refresh the known list in LayoutAndAccessibilityTests.swift (AuditFindings).
set -euo pipefail
cd "$(dirname "$0")/.."

WHICH="${1:-both}"
ONLY="${2:-}"
DEVICE_TYPE=com.apple.CoreSimulator.SimDeviceType
RESULTS=build/ui-tests
WORK=$(mktemp -d)
CREATED=""
STUB_PID=""

cleanup() {
  [ -n "$STUB_PID" ] && kill "$STUB_PID" >/dev/null 2>&1 || true
  if [ -n "${UITEST_KEEP:-}" ]; then CREATED=""; fi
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

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

# A throwaway certificate authority and a certificate for 127.0.0.1, made fresh
# every run and deleted with $WORK.
make_certificates() {
  local dir="$WORK/tls"
  mkdir -p "$dir"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=SnapSiphon UI test CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$dir/ca.key" -out "$dir/ca.pem" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=127.0.0.1" \
    -keyout "$dir/server.key" -out "$dir/server.csr" 2>/dev/null
  printf 'subjectAltName=IP:127.0.0.1,DNS:localhost\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' \
    > "$dir/server.ext"
  openssl x509 -req -in "$dir/server.csr" -CA "$dir/ca.pem" -CAkey "$dir/ca.key" \
    -CAcreateserial -days 2 -sha256 -extfile "$dir/server.ext" -out "$dir/server.pem" 2>/dev/null
}

# Three small generated PNGs: sample photos with nothing personal in them.
make_photos() {
  mkdir -p "$WORK/photos"
  python3 - "$WORK/photos" <<'EOF'
import struct, sys, zlib
def png(path, rgb, size=64):
    row = b"\x00" + bytes(rgb) * size
    raw = row * size
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
for i, rgb in enumerate([(220, 60, 60), (60, 180, 90), (50, 90, 220)], 1):
    png(f"{sys.argv[1]}/sample-{i}.png", rgb)
EOF
}

make_certificates
make_photos
HTTPS_PORT=$(free_port)
HTTP_PORT=$(free_port)
CLOSED_PORT=$(free_port)   # nothing listens here
python3 scripts/ui-test-storage.py "$WORK/tls/server.pem" "$WORK/tls/server.key" \
  "$HTTPS_PORT" "$HTTP_PORT" > "$WORK/stub.out" 2> "$WORK/stub.log" &
STUB_PID=$!
for _ in $(seq 1 50); do grep -q ready "$WORK/stub.out" 2>/dev/null && break; sleep 0.1; done
grep -q ready "$WORK/stub.out" || { echo "The pretend bucket didn't start:"; cat "$WORK/stub.log"; exit 1; }

DERIVED="$WORK/build"
[ -n "${UITEST_KEEP:-}" ] && DERIVED="$RESULTS/DerivedData"
xcodegen generate --quiet   # An old project would leave out newly added files.
# Ad-hoc signed, because the simulator keychain rejects unsigned apps.
$LIMIT xcodebuild -project SnapSiphon.xcodeproj -scheme SnapSiphonUITests -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" \
  -quiet build-for-testing CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
XCTESTRUN=$(ls "$DERIVED"/Build/Products/*.xctestrun | head -1)

mkdir -p "$RESULTS"
FAILED=""
run_on() {   # run_on NAME DEVICE_TYPE
  local name=$1 type=$2
  local udid fresh=""
  udid=$(xcrun simctl list devices | grep -E "^ +$name \(" | grep -oE '[0-9A-F-]{36}' | head -1 || true)
  if [ -z "${UITEST_KEEP:-}" ] || [ -z "$udid" ]; then
    # Only a leftover simulator of exactly this name, from an interrupted run.
    [ -n "$udid" ] && xcrun simctl delete "$udid" >/dev/null 2>&1
    udid=$(xcrun simctl create "$name" "$DEVICE_TYPE.$type")
    fresh=1
  fi
  CREATED="$CREATED $udid"
  xcrun simctl bootstatus "$udid" -b >/dev/null
  xcrun simctl keychain "$udid" add-root-cert "$WORK/tls/ca.pem"
  if [ -n "$fresh" ]; then xcrun simctl addmedia "$udid" "$WORK"/photos/*.png; fi
  # Enrol Face ID / Touch ID, so Settings and script exports really ask. Tests
  # answer the prompt with a simulated match or non-match.
  xcrun simctl spawn "$udid" notifyutil -s com.apple.BiometricKit.enrollmentChanged 1
  xcrun simctl spawn "$udid" notifyutil -p com.apple.BiometricKit.enrollmentChanged
  xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged --batteryLevel 100

  local only=()
  [ -n "$ONLY" ] && only=(-only-testing "SnapSiphonUITests/$ONLY")
  rm -rf "$RESULTS/$name.xcresult"
  echo "== $name ($type) =="
  if TEST_RUNNER_SNAPSIPHON_UITEST_HTTPS_PORT=$HTTPS_PORT \
     TEST_RUNNER_SNAPSIPHON_UITEST_HTTP_PORT=$HTTP_PORT \
     TEST_RUNNER_SNAPSIPHON_UITEST_CLOSED_PORT=$CLOSED_PORT \
     TEST_RUNNER_SNAPSIPHON_UITEST_DEVICE=$name \
     TEST_RUNNER_SNAPSIPHON_UITEST_AUDIT_SURVEY=${UITEST_AUDIT_SURVEY:-} \
     $LIMIT xcodebuild test-without-building -xctestrun "$XCTESTRUN" \
       -destination "id=$udid" -resultBundlePath "$RESULTS/$name.xcresult" \
       ${only[@]+"${only[@]}"} 2>&1 | tee "$RESULTS/$name.log" | grep -E '^(Test Case|Test Suite|\s+Executed|.*error:|.*Expected failure|\*\* )' ; then
    :
  fi
  if ! grep -q '\*\* TEST EXECUTE SUCCEEDED \*\*' "$RESULTS/$name.log"; then
    FAILED="$FAILED $name"
  fi
  if [ -z "${UITEST_KEEP:-}" ]; then xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true; fi
}

case "$WHICH" in
  small) run_on ss-ui-small iPhone-SE-3rd-generation ;;
  large) run_on ss-ui-large iPhone-17-Pro-Max ;;
  both)  run_on ss-ui-small iPhone-SE-3rd-generation
         run_on ss-ui-large iPhone-17-Pro-Max ;;
  *) echo "usage: scripts/ui-tests.sh [small|large|both] [TestClass[/testMethod]]"; exit 2 ;;
esac

if [ -n "$FAILED" ]; then
  echo "UI tests failed on:$FAILED (logs and result bundles in $RESULTS)"
  exit 1
fi
echo "UI tests passed (result bundles in $RESULTS)"
