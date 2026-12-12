#!/bin/zsh
# Builds "Immich Camera Sync.app" and installs it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Immich Camera Sync.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 -target arm64-apple-macos13.0 \
  -framework Cocoa -framework ImageCaptureCore -framework ServiceManagement -framework UserNotifications \
  Sources/main.swift -o "$APP/Contents/MacOS/ImmichCameraSync"

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  pkill -x ImmichCameraSync 2>/dev/null || true
  rm -rf ~/Applications/"Immich Camera Sync.app"
  cp -R "$APP" ~/Applications/
  open ~/Applications/"Immich Camera Sync.app"
  echo "Installed and launched ~/Applications/Immich Camera Sync.app"
fi
