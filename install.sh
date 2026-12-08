#!/bin/sh
# Builds index2paste, signs it, and (re)loads it
# as a LaunchAgent with the secrets from .env.
set -eu
cd "$(dirname "$0")"
. ./.env
mkdir -p build
swiftc -O -swift-version 5 main.swift -o build/index2paste
# An Apple Development identity keeps the Accessibility grant across rebuilds; an ad-hoc signature needs it re-granted
# after each rebuild.
identity=$(security find-identity -v -p codesigning | grep -q "Apple Development" && echo "Apple Development" || echo -)
codesign --force --sign "$identity" --identifier dev.index2paste build/index2paste

label=dev.index2paste
plist="$HOME/Library/LaunchAgents/$label.plist"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$PWD/build/index2paste</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>WEBHOOK_SIGNING_SECRET</key><string>$WEBHOOK_SIGNING_SECRET</string>
    <key>AQUA_API_KEY</key><string>$AQUA_API_KEY</string>
    <key>PORT</key><string>${PORT:-8788}</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/index2paste.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/index2paste.log</string>
</dict></plist>
PLIST
chmod 600 "$plist"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
while launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; do sleep 0.2; done
launchctl bootstrap "gui/$(id -u)" "$plist"
echo "running; logs: tail -f ~/Library/Logs/index2paste.log"
