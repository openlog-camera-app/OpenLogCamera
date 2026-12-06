#!/bin/bash
# Verifies the unsigned IPA artifact. Usage: scripts/verify_ipa.sh OpenLogCamera.ipa   (run on macOS)
set -euo pipefail
IPA="$1"; W=$(mktemp -d)
fail() { echo "VERIFY FAIL: $*"; exit 1; }
unzip -tq "$IPA" >/dev/null || fail "not a valid zip"
unzip -q "$IPA" -d "$W"
APP=$(ls -d "$W"/Payload/*.app 2>/dev/null | head -1); [ -n "$APP" ] || fail "no Payload/*.app"
echo "app: $APP"
plutil -lint "$APP/Info.plist" >/dev/null || fail "Info.plist invalid"
EXE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist"); BID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")
[ -f "$APP/$EXE" ] || fail "executable $EXE missing"
echo "bundle id: $BID  executable: $EXE"
file "$APP/$EXE" | grep -q "Mach-O 64-bit executable arm64" || fail "not arm64 Mach-O"
lipo -archs "$APP/$EXE" | grep -qx arm64 || fail "lipo archs not exactly arm64"
vtool -show-build "$APP/$EXE" | tee "$W/vtool.txt"; grep -q "platform IOS$" "$W/vtool.txt" || grep -Eq "platform +IOS$" "$W/vtool.txt" || fail "Mach-O platform is not iOS (device)"
grep -qi "SIMULATOR" "$W/vtool.txt" && fail "simulator platform"
otool -L "$APP/$EXE" | tee "$W/otool.txt"
for fw in AVFoundation Metal CoreVideo CoreMedia; do grep -q "$fw.framework" "$W/otool.txt" || echo "note: $fw not linked directly (may be autolinked)"; done
for k in NSCameraUsageDescription NSMicrophoneUsageDescription NSPhotoLibraryAddUsageDescription; do /usr/libexec/PlistBuddy -c "Print :$k" "$APP/Info.plist" >/dev/null || fail "missing $k"; done
[ -f "$APP/default.metallib" ] || fail "default.metallib missing"
for l in OpenLogV1_to_Rec709_Technical OpenLogV1_to_HLG_BT2020_Technical OpenLogV1_to_Linear_Rec2020_Technical GothamTealNoir_Creative; do
  f=$(find "$APP" -name "$l.cube" | head -1); [ -n "$f" ] || fail "LUT $l missing"; done
find "$APP" -name '*.swift' -o -name '*.py' -o -name '*.xcodeproj' | grep -q . && fail "source files inside app"
find "$APP" -name '*.dylib' | grep -q . && echo "note: embedded dylibs present"
codesign -d --entitlements - "$APP" 2>&1 | grep -q "application-identifier" && fail "unexpected entitlements"
echo "SHA256: $(shasum -a 256 "$IPA" | cut -d' ' -f1)"
echo "VERIFY OK (static checks only; not installed, not run)"
