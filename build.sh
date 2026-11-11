#!/bin/sh
# Builds Switchboard.app into ./build. Usage: ./build.sh [--install]
#   --install  also copies the app to /Applications and launches it
set -eu
cd "$(dirname "$0")"

swift build -c release --arch arm64 --arch x86_64
bin="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/Switchboard"

app="build/Switchboard.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/Switchboard"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.switchboard.app</string>
  <key>CFBundleName</key><string>Switchboard</string>
  <key>CFBundleDisplayName</key><string>Switchboard</string>
  <key>CFBundleExecutable</key><string>Switchboard</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Switchboard opens the exact chat you click in the Claude app.</string>
</dict>
</plist>
PLIST

# Switchboard Bridge, the Mac half of the iPhone app (Phone/). It's built with Xcode because it
# uses iCloud, which needs a provisioning profile; without xcodegen, Switchboard is built without it.
if command -v xcodegen >/dev/null 2>&1 && [ -f Phone/project.yml ]; then
  if (cd Phone && xcodegen generate --quiet && xcodebuild -project SwitchboardPhone.xcodeproj -scheme SwitchboardBridge \
        -configuration Release -destination 'platform=macOS' -derivedDataPath build \
        -allowProvisioningUpdates -allowProvisioningDeviceRegistration build > build-bridge.log 2>&1); then
    mkdir -p "$app/Contents/Helpers"
    cp -R "Phone/build/Build/Products/Release/Switchboard Bridge.app" "$app/Contents/Helpers/"
    echo "Included Switchboard Bridge (for the iPhone app)"
  else
    echo "Skipped Switchboard Bridge: its Xcode build failed (see Phone/build-bridge.log)"
  fi
fi

# Sign with a personal Apple Development certificate when there is one: macOS ties permissions
# (Accessibility, notifications) to the signature, and an ad-hoc signature changes on every build.
# Override with SIGN_IDENTITY="..." ./build.sh
identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)}"
if [ -n "$identity" ] && codesign --force --sign "$identity" "$app" >/dev/null 2>&1; then
  echo "Signed with $identity"
else
  codesign --force --sign - "$app" >/dev/null
  echo "Signed ad-hoc (permissions reset on each rebuild)"
fi
echo "Built $app"

if [ "${1:-}" = "--install" ]; then
  pkill -x Switchboard 2>/dev/null || true
  pkill -x "Switchboard Bridge" 2>/dev/null || true
  rm -rf /Applications/Switchboard.app
  cp -R "$app" /Applications/
  open /Applications/Switchboard.app
  echo "Installed to /Applications and launched"
fi
