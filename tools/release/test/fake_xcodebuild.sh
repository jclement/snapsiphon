# The body of the stand-in xcodebuild. Test switches are files in $STUB_STATE.
previous=""
for argument in "$@"; do
  case "$previous" in
    -archivePath) archive="$argument" ;;
    -authenticationKeyPath) key="$argument" ;;
  esac
  case "$argument" in
    MARKETING_VERSION=*) version="${argument#*=}" ;;
    CURRENT_PROJECT_VERSION=*) build="${argument#*=}" ;;
    GIT_COMMIT_HASH=*) hash="${argument#*=}" ;;
  esac
  previous="$argument"
done
app="$archive/Products/Applications/SnapSiphon.app"

if [ "$1" != "-exportArchive" ]; then
  echo "$build" >> "$STUB_STATE/archives"
# PAUSE ARCHIVE
  if [ -e "$STUB_STATE/archive-fails" ]; then echo "error: fake archive failure"; exit 65; fi
  mkdir -p "$app"
  touch "$app/PrivacyInfo.xcprivacy"
  family=1
  if [ -e "$STUB_STATE/archive-is-ipad" ]; then family=2; fi
  cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>ca.straybits.snapsiphon</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>SnapSiphonGitCommit</key><string>$hash</string>
<key>UIDeviceFamily</key><array><integer>$family</integer></array>
</dict></plist>
PLIST
  exit 0
fi

# Like the real one, this prints its whole command line.
echo "Command line invocation: xcodebuild $*"
echo "$key" > "$STUB_STATE/key-path"
stat -f %Lp "$key" > "$STUB_STATE/key-mode"
uploaded_version=$(plutil -extract CFBundleShortVersionString raw "$app/Info.plist")
uploaded_build=$(plutil -extract CFBundleVersion raw "$app/Info.plist")
echo attempt >> "$STUB_STATE/upload-attempts"
# PAUSE UPLOAD
if [ -e "$STUB_STATE/change-repository" ]; then echo changed > "$(dirname "$(dirname "$archive")")/changed.txt"; fi
if [ -e "$STUB_STATE/upload-fails" ]; then echo "error: fake upload failure"; exit 70; fi
if grep -q " $uploaded_build$" "$STUB_STATE/uploaded" 2>/dev/null; then echo "error: duplicate build"; exit 71; fi
echo "$uploaded_version $uploaded_build" >> "$STUB_STATE/uploaded"
if [ -e "$STUB_STATE/upload-response-lost" ]; then echo "error: connection lost"; exit 72; fi
