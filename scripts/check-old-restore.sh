#!/bin/bash
# Runs restore scripts from older versions against the buckets the tests save.
# Not part of `mise run check`, because it needs the git tags and takes longer.
#
#   scripts/check-old-restore.sh FIXTURES [TAG...]     (default: v0.2.0 v0.2.6)
#
# To save the buckets, set TEST_RUNNER_SNAPSIPHON_FIXTURES to an empty folder
# and run the unit tests. Each script is built from its own tag's
# RestoreScript.swift. Versions before 0.2 can't read this repository format.
set -euo pipefail
cd "$(dirname "$0")/.."

fixtures="${1:?usage: check-old-restore.sh FIXTURES [TAG...]}"
shift
[ $# -gt 0 ] || set -- v0.2.0 v0.2.6

work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT

# The only types RestoreScript needs. check-restore.py fills in the real folder
# and key from each saved bucket.
cat > "$work/main.swift" <<'SWIFT'
import Foundation
struct S3Config {
    var endpoint = "s3.example.com", region = "us-east-1", bucket = "photos", prefix = "p"
    var usesPathStyle = true
}
struct S3Credentials {
    var accessKeyID = "id", secretAccessKey = "secret"
    var sessionToken: String?
}
print(RestoreScript.build(config: S3Config(), credentials: S3Credentials(), ageSecret: nil))
SWIFT

failed=0
for tag in "$@"; do
  mkdir "$work/$tag"
  git show "$tag:SnapSiphon/Models/RestoreScript.swift" > "$work/$tag/RestoreScript.swift"
  xcrun swiftc -o "$work/$tag/build" "$work/main.swift" "$work/$tag/RestoreScript.swift"
  "$work/$tag/build" > "$work/$tag/restore.py"
  echo "== $tag"
  scripts/check-restore.py "$fixtures" --script "$work/$tag/restore.py" || failed=1
done
exit $failed
