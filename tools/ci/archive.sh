#!/bin/bash
set -euo pipefail
# ARCHS, not -arch: xcodebuild refuses -arch with a destination
# ("destination implies architecture")
xcodebuild -project iSH.xcodeproj -scheme iSH-ARM64 -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -archivePath "$RUNNER_TEMP/iSH-ARM64.xcarchive" ARCHS=arm64 CODE_SIGNING_ALLOWED=NO archive
