#!/bin/sh
# Run against an iOS Simulator UDID on a Mac with Xcode and XcodeGen.
# Use a disposable device: the OSC 52 test writes its clipboard.
set -eu
device=${1:?usage: tests/terminal/run.sh SIMULATOR_UDID}
shift
cd "$(dirname "$0")"
root=$(cd ../.. && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/ish-ghostty.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# Use the same test harness with either the current or a baseline terminal.
app=${ISH_TERMINAL_SOURCE:-../../app}
# The benchmark baselines predate GhosttyBridge.setTerminalFrame.
if [ -n "${ISH_TERMINAL_SOURCE:-}" ]; then
    set -- "$@" 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ISH_TERMINAL_BASELINE'
fi
cp TTYFixture.[hm] TerminalIOTests.swift "$app"/Terminal.[hm] ../../app/DelayedUITask.[hm] "$work/"
cp project.yml Host.swift GhosttyTests.swift GestureTests.swift Preferences.m "$work/"
sessions=${ISH_SESSION_SOURCE:-../../app}
cp "$sessions"/TerminalSession.[hm] "$sessions"/TabBarView.[hm] TerminalSessionTests.m "$work/"
cp ../../app/TerminalShell.h ../../app/MainMenu.h ../../app/AppDelegate.h "$work/"
cp ../../app/QuickSession.swift QuickSessionTests.swift TerminalShellTests.m "$work/"
cp ../../app/Usage*.swift ../../app/ProcessUsage.[hm] UsageFixture.m UsageTests.swift "$work/"
cp "$app"/GhosttyBridge.swift ../../app/TerminalPaste.swift ../../app/Theme.[hm] ../../app/UserPreferences.[hm] "$work/"
mkdir -p "$work/fs/proc"
cp ../../fs/proc/ish.h "$work/fs/proc/"
cd "$work"
xcodegen generate
xcodebuild -project GhosttyTests.xcodeproj -scheme GhosttyHost \
    -destination "platform=iOS Simulator,id=$device" "ISH_ROOT=$root" "$@" test
