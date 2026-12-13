#!/bin/sh
# Run against an iOS Simulator UDID on a Mac with Xcode and XcodeGen.
# Use a disposable device: the OSC 52 test writes its clipboard.
set -eu
device=${1:?usage: tests/terminal/run.sh SIMULATOR_UDID}
cd "$(dirname "$0")"
work=$(mktemp -d "${TMPDIR:-/tmp}/ish-ghostty.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cp project.yml Host.swift GhosttyTests.swift GestureTests.swift Preferences.m "$work/"
cp ../../app/GhosttyBridge.swift ../../app/Theme.[hm] ../../app/UserPreferences.[hm] "$work/"
mkdir -p "$work/fs/proc"
cp ../../fs/proc/ish.h "$work/fs/proc/"
cd "$work"
xcodegen generate
xcodebuild -project GhosttyTests.xcodeproj -scheme GhosttyHost \
    -destination "platform=iOS Simulator,id=$device" test
