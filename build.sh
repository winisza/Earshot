#!/bin/zsh
# Builds Earshot.app (Apple Silicon) into ./build. Pass --install to copy it to ~/Applications, or
# --release to pack it as build/Earshot-<version>.zip.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Earshot.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/icon

echo "Compiling…"
swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos14.4 \
  -framework SwiftUI -framework AppKit -framework CoreAudio -framework AVFoundation -framework Accelerate \
  Sources/*.swift -o "$APP/Contents/MacOS/Earshot"

cp Resources/Info.plist "$APP/Contents/Info.plist"

if [[ ! -f build/icon/AppIcon.icns ]]; then
  echo "Drawing icon…"
  swift Tools/make_icon.swift build/icon/icon_1024.png
  ICONSET=build/icon/AppIcon.iconset
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) build/icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o build/icon/AppIcon.icns
fi
cp build/icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Control Center extension (macOS 26+). It must be signed before the app that contains it.
APPEX="$APP/Contents/PlugIns/EarshotControls.appex"
mkdir -p "$APPEX/Contents/MacOS"
echo "Compiling Control Center extension…"
# Extensions must start in _NSExtensionMain (as Xcode links them), not the Swift main;
# otherwise the system's extension setup never runs and the extension crashes on launch.
# The module name must match "EarshotControls" in Controls/Metadata.appintents.
swiftc -O -swift-version 5 -parse-as-library -application-extension \
  -module-name EarshotControls \
  -target arm64-apple-macos26.0 \
  -framework WidgetKit -framework SwiftUI -framework AppIntents -framework AppKit \
  -Xlinker -e -Xlinker _NSExtensionMain \
  Controls/EarshotControls.swift -o "$APPEX/Contents/MacOS/EarshotControls"
cp Controls/Info.plist "$APPEX/Contents/Info.plist"
mkdir -p "$APPEX/Contents/Resources"
cp -R Controls/Metadata.appintents "$APPEX/Contents/Resources/"
# Fail the build if the hand-written metadata no longer matches the compiled intent type.
# (grep without -q reads all of nm's output; quitting early would make nm, and the build, fail.)
nm "$APPEX/Contents/MacOS/EarshotControls" | grep 's15EarshotControls24RecordWhatsPlayingIntentV' >/dev/null \
  || { echo "Intent type name doesn't match Metadata.appintents"; exit 1; }
codesign --force --sign - --entitlements Controls/Controls.entitlements "$APPEX"

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--release" ]]; then
  ZIP="build/Earshot-$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist").zip"
  rm -f "$ZIP"
  # Without extended attributes: they'd become extra files that break the signature in some unzip tools.
  ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" "$ZIP"
  echo "Packed $ZIP"
fi

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/Earshot.app
  ditto "$APP" ~/Applications/Earshot.app
  # Tell Launch Services about the app (earshot:// links) and its Control Center extension.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f ~/Applications/Earshot.app
  pluginkit -a ~/Applications/Earshot.app/Contents/PlugIns/EarshotControls.appex
  echo "Installed to ~/Applications/Earshot.app"
fi
