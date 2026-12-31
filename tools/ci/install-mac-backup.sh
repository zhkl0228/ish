#!/bin/bash
# Run as the logged-in build user on the dedicated Mac. Install a reviewed
# copy outside all checkouts. Updating master never updates the poller.
set -euo pipefail
export PATH=/opt/homebrew/bin:/opt/homebrew/opt/rustup/bin:/usr/bin:/bin:/usr/sbin:/sbin
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
label=net.zhkl0228.ish-ci-backup
domain="gui/$(id -u)"
base="$HOME/ish-build/ci-backup"
plist="$HOME/Library/LaunchAgents/$label.plist"
cd "$(dirname "$0")"
for tool in gh git gtimeout python3 meson ninja xcodegen rustup cargo lld; do
    command -v "$tool" >/dev/null
done
test "$(gh api user --jq .login)" = zhkl0228
xcodebuild -version | grep -Fx 'Xcode 27.2'
rustup target list --installed | grep -Fx aarch64-apple-ios
mkdir -p "$base" "$HOME/Library/LaunchAgents"
install -m 700 mac_backup.py "$base/mac_backup.py"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>/opt/homebrew/bin/python3</string><string>-I</string><string>$base/mac_backup.py</string>
</array>
<key>EnvironmentVariables</key><dict>
<key>PATH</key><string>$PATH</string>
<key>GH_PROMPT_DISABLED</key><string>1</string>
<key>GIT_TERMINAL_PROMPT</key><string>0</string>
</dict>
<key>WorkingDirectory</key><string>$base</string>
<key>StartInterval</key><integer>60</integer>
<key>RunAtLoad</key><true/>
<key>StandardErrorPath</key><string>$base/poller.log</string>
<key>StandardOutPath</key><string>$base/poller.log</string>
</dict></plist>
PLIST
plutil -lint "$plist"
if ! launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootstrap "$domain" "$plist"
fi
launchctl print "$domain/$label"
