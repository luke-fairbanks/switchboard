#!/bin/sh
# Builds the Switchboard iPhone app and installs it on your iPhone: paired with this Mac (cable or
# same Wi-Fi), unlocked, with Developer Mode on. Usage: Phone/install-iphone.sh [UDID]
set -eu
cd "$(dirname "$0")"

device="${1:-$(xcrun devicectl list devices 2>/dev/null | grep physical | grep iPhone | grep -E "available|connected" \
  | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}' | head -1)}"
if [ -z "$device" ]; then
  echo "No iPhone available. Unlock it and keep it on the same Wi-Fi as this Mac (or plug it in), then try again."
  exit 1
fi

xcodegen generate --quiet
xcodebuild -project SwitchboardPhone.xcodeproj -scheme Switchboard -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration build > build-ios.log 2>&1 \
  || { echo "Build failed; see Phone/build-ios.log"; exit 1; }
xcrun devicectl device install app --device "$device" build/Build/Products/Release-iphoneos/Switchboard.app
xcrun devicectl device process launch --device "$device" com.lukefairbanks.switchboard >/dev/null
echo "Installed and opened Switchboard on your iPhone"
