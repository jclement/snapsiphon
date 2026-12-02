#!/bin/bash
# Live-server tests: the app's real storage code against a real S3 server over
# real HTTPS, on this Mac only. See "Live-server tests" in README.md.
#
#   tools/live/run.sh            (mise run test:live)
#   LIVE_LARGE=1 tools/live/run.sh   also a multi-GB file (mise run test:live:large)
#   LIVE_ONLY="SnapSiphonLiveTests/LiveUploadTests" tools/live/run.sh   some tests only
#   LIVE_RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-26-4 ...   another iOS runtime
#
# Builds nanos3 from NANOS3_SRC (default ~/Developer/nanos3) without changing
# that checkout, makes a throwaway CA, starts nanos3 and tools/live/faultproxy
# on 127.0.0.1 with HTTPS, creates a simulator named ss-live that trusts only
# that CA, runs the SnapSiphonLive test scheme, then real exported restore
# scripts against the same server. Everything is torn down afterwards, even on
# failure. LIVE_KEEP=1 keeps the work folder (never the simulator).
#
# Nothing here may reach another machine: every address is 127.0.0.1.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
nanos3_src=${NANOS3_SRC:-$HOME/Developer/nanos3}
sim_name=ss-live
bundle_id=ca.straybits.snapsiphon
live=$(mktemp -d "${TMPDIR:-/tmp}/snapsiphon-live.XXXXXX")
pids=()
sim_udid=""
status=0

say() { printf '\n==> %s\n' "$*"; }

cleanup() {
  local code=$?
  say "Cleaning up"
  for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" 2>/dev/null || true; done
  if [ -n "$sim_udid" ]; then
    xcrun simctl shutdown "$sim_udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$sim_udid" >/dev/null 2>&1 || true
    echo "deleted simulator $sim_name ($sim_udid)"
  fi
  if [ "${LIVE_KEEP:-0}" = 1 ]; then
    echo "kept $live"
  else
    rm -rf "$live"
  fi
  exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

mkdir -p "$live/bin" "$live/tls" "$live/data/.nanos3" "$live/restores" "$live/media"

say "Building nanos3 from $nanos3_src"
nanos3_commit=$(git -C "$nanos3_src" rev-parse HEAD)
nanos3_dirty=$(git -C "$nanos3_src" status --porcelain --untracked-files=no | wc -l | tr -d ' ')
echo "nanos3 commit $nanos3_commit ($nanos3_dirty changed tracked files)"
printf '%s %s\n' "$nanos3_commit" "$nanos3_dirty" > "$live/nanos3-commit"
# -trimpath and -o outside the checkout: the build writes nothing there.
(cd "$nanos3_src" && CGO_ENABLED=0 GOFLAGS=-mod=readonly go build -trimpath -o "$live/bin/nanos3" .)
(cd "$repo/tools/live/faultproxy" && CGO_ENABLED=0 go build -trimpath -o "$live/bin/faultproxy" .)

say "Making a throwaway CA and certificate for 127.0.0.1"
tls=$live/tls
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
  -subj "/CN=SnapSiphon live tests throwaway CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -addext "subjectKeyIdentifier=hash" \
  -keyout "$tls/ca.key" -out "$tls/ca.pem" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/CN=127.0.0.1" -keyout "$tls/server.key" -out "$tls/server.csr" 2>/dev/null
printf '%s\n' "subjectAltName=IP:127.0.0.1,DNS:localhost" "extendedKeyUsage=serverAuth" \
  "keyUsage=critical,digitalSignature" "basicConstraints=critical,CA:FALSE" \
  "subjectKeyIdentifier=hash" "authorityKeyIdentifier=keyid,issuer" > "$tls/ext"
# Python 3.13+ checks strictly and needs the key identifiers.
openssl x509 -req -in "$tls/server.csr" -CA "$tls/ca.pem" -CAkey "$tls/ca.key" -CAcreateserial \
  -days 2 -extfile "$tls/ext" -out "$tls/server.pem" 2>/dev/null

say "Configuring nanos3 buckets and keys"
python3 - "$live" <<'PY'
import base64, datetime, hashlib, hmac, json, os, secrets, socket, string, sys
live = sys.argv[1]
master = secrets.token_bytes(32)
def key_id():
    return "NANO" + "".join(secrets.choice(string.ascii_uppercase + string.digits) for _ in range(16))
def secret(kid):
    mac = hmac.new(master, b"nanos3-s3-secret\x00" + kid.encode(), hashlib.sha256).digest()
    return base64.urlsafe_b64encode(mac).rstrip(b"=").decode()[:40]
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
# live: ordinary bucket. A read-write key, and an append key that can never
# delete or overwrite (nanos3 also refuses it an Abort, as a delete).
# appendbucket: the bucket itself refuses overwrites and deletes, whoever asks.
layout = {"live": (False, ["rw", "append"]), "appendbucket": (True, ["rw"])}
config = {"version": 1, "buckets": []}
creds = {}
for name, (append_only, roles) in layout.items():
    keys = []
    for role in roles:
        kid = key_id()
        keys.append({"id": kid, "role": role, "created": now, "lastUsed": "0001-01-01T00:00:00Z"})
        creds[f"{name}.{role}"] = {"id": kid, "secret": secret(kid), "bucket": name}
    config["buckets"].append({"name": name, "created": now, "appendOnly": append_only,
                              "maxSize": 0, "retainSecs": 0, "keys": keys})
with open(f"{live}/data/.nanos3/config.json", "w") as f:
    json.dump(config, f, indent=2)
os.chmod(f"{live}/data/.nanos3/config.json", 0o600)
def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close(); return port
port = free_port()
with open(f"{live}/master.hex", "w") as f:
    f.write(master.hex())
with open(f"{live}/nanos3-port", "w") as f:
    f.write(str(port))
with open(f"{live}/creds.json", "w") as f:
    json.dump(creds, f)
PY
nanos3_port=$(cat "$live/nanos3-port")

say "Starting nanos3 on 127.0.0.1:$nanos3_port"
NANOS3_MASTER_KEY=$(cat "$live/master.hex") "$live/bin/nanos3" \
  --data "$live/data" --listen "127.0.0.1:$nanos3_port" \
  --tls-cert "$tls/server.pem" --tls-key "$tls/server.key" \
  --admin-password "$(openssl rand -hex 16)" --multipart-ttl 0 --region earth-1 \
  > "$live/nanos3.log" 2>&1 &
pids+=($!)
for _ in $(seq 1 100); do
  curl -fsS --cacert "$tls/ca.pem" "https://127.0.0.1:$nanos3_port/healthz" >/dev/null 2>&1 && break
  /bin/sleep 0.1
done
curl -fsS --cacert "$tls/ca.pem" "https://127.0.0.1:$nanos3_port/healthz" >/dev/null

say "Starting the fault proxy"
"$live/bin/faultproxy" --upstream "https://127.0.0.1:$nanos3_port" --ca "$tls/ca.pem" \
  --cert "$tls/server.pem" --key "$tls/server.key" --port-file "$live/proxy-port" \
  > "$live/proxy.log" 2>&1 &
pids+=($!)
for _ in $(seq 1 100); do [ -s "$live/proxy-port" ] && break; /bin/sleep 0.1; done
proxy_port=$(cat "$live/proxy-port")
curl -fsS --cacert "$tls/ca.pem" "https://127.0.0.1:$proxy_port/_proxy/log" >/dev/null
echo "proxy on 127.0.0.1:$proxy_port"

python3 - "$live" "$proxy_port" "$nanos3_port" "${LIVE_LARGE:-0}" <<'PY'
import json, sys
live, proxy, direct, large = sys.argv[1:]
creds = json.load(open(f"{live}/creds.json"))
json.dump({"dir": live, "proxy": f"127.0.0.1:{proxy}", "direct": f"127.0.0.1:{direct}",
           "region": "earth-1", "keys": creds, "large": large == "1",
           "caFile": f"{live}/tls/ca.pem"}, open(f"{live}/env.json", "w"), indent=2)
PY

say "Creating simulator $sim_name"
# Our own name only: a leftover from an interrupted run is ours to replace.
for old in $(xcrun simctl list devices -j | python3 -c '
import json, sys
for devs in json.load(sys.stdin)["devices"].values():
    for d in devs:
        if d["name"] == "ss-live": print(d["udid"])'); do
  xcrun simctl shutdown "$old" >/dev/null 2>&1 || true
  xcrun simctl delete "$old"
done
runtime=${LIVE_RUNTIME:-}
[ -n "$runtime" ] || runtime=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
rs = [r for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"] and r["platform"] == "iOS"]
print(sorted(rs, key=lambda r: [int(x) for x in r["version"].split(".")])[-1]["identifier"])')
sim_udid=$(xcrun simctl create "$sim_name" com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$runtime")
echo "$sim_name is $sim_udid ($runtime)"
xcrun simctl boot "$sim_udid"
xcrun simctl bootstatus "$sim_udid" -b >/dev/null
xcrun simctl keychain "$sim_udid" add-root-cert "$tls/ca.pem"

say "Making test videos and photos"
"$repo/tools/live/make-media.sh" "$live/media"

say "Running the live test suite on $sim_name"
cd "$repo"
xcodegen generate --quiet
only=()
for t in ${LIVE_ONLY:-}; do only+=("-only-testing:$t"); done
derived=$repo/build/live-derived
xcodebuild -project SnapSiphon.xcodeproj -scheme SnapSiphonLive -destination "id=$sim_udid" \
  -derivedDataPath "$derived" -quiet build-for-testing CODE_SIGNING_ALLOWED=NO
# Photos access is granted to the installed app, so the engine tests never
# meet the system prompt (a grant before installing doesn't stick).
xcrun simctl install "$sim_udid" "$derived/Build/Products/Debug-iphonesimulator/SnapSiphon.app"
xcrun simctl privacy "$sim_udid" grant photos "$bundle_id"
xcrun simctl privacy "$sim_udid" grant photos-add "$bundle_id"
set +e
TEST_RUNNER_SNAPSIPHON_LIVE_DIR="$live" \
xcodebuild -project SnapSiphon.xcodeproj -scheme SnapSiphonLive ${only[@]+"${only[@]}"} \
  -destination "id=$sim_udid" -derivedDataPath "$derived" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 900 -maximum-test-execution-time-allowance 1800 \
  -resultBundlePath "$live/live.xcresult" -quiet test-without-building CODE_SIGNING_ALLOWED=NO 2>&1 \
  | tee "$live/xcodebuild.log"
xcode_status=${PIPESTATUS[0]}
set -e
echo "xcodebuild exit $xcode_status"
"$repo/tools/live/xcresult-summary.py" "$live/live.xcresult" | tee "$live/test-summary.txt" || true
[ "$xcode_status" -eq 0 ] || status=1

say "Restoring with the exported scripts over HTTPS"
set +e
python3 "$repo/tools/live/check-live-restores.py" "$live"
restore_status=$?
set -e
echo "restores exit $restore_status"
[ "$restore_status" -eq 0 ] || status=1

say "Summary"
echo "nanos3 $nanos3_commit; xcodebuild exit $xcode_status; restores exit $restore_status"
if [ "$status" -ne 0 ]; then
  echo "--- last lines of nanos3.log"; tail -20 "$live/nanos3.log" || true
  echo "--- last lines of proxy.log"; tail -20 "$live/proxy.log" || true
fi
exit "$status"
