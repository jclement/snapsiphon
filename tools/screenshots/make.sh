#!/bin/bash
# Makes the final App Store screenshots: captures the app, adds captions, then
# records which version of the app they show. Run it with: mise run screenshots
set -euo pipefail
cd "$(dirname "$0")/../.."

# Taken before the capture, so a change made during it is noticed.
before=$(ruby tools/release/release.rb fingerprint)
scripts/screenshots.sh
xcrun swift tools/screenshots/compose.swift store
ruby tools/release/release.rb screenshots-done "$before"
echo "✓ done. Look at every image in fastlane/screenshots before you commit them."
