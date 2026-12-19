#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
IDENTITY="${SIGNING_IDENTITY:--}"
APP="$PWD/outputs/RedmiBudsBar.app"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
mkdir -p outputs
if [[ "${1:-}" == --universal ]]; then
  swift build -c release -Xswiftc -Osize --arch arm64 --arch x86_64
  BUILD_DIR="$(swift build -c release -Xswiftc -Osize --arch arm64 --arch x86_64 --show-bin-path)"
else
  swift build -c release -Xswiftc -Osize
  BUILD_DIR="$(swift build -c release -Xswiftc -Osize --show-bin-path)"
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

for BIN in RedmiBudsBar RedmiBudsBarWatcher RedmiBudsBarUI; do
  cp "$BUILD_DIR/$BIN" "$APP/Contents/MacOS/$BIN"
  strip -x "$APP/Contents/MacOS/$BIN"
  # SwiftPM's Xcode build driver can record the deployment target as the SDK.
  # Normalize each copied executable before signing, without driver-specific linker flags.
  xcrun vtool -set-build-version macos 14.0 "$SDK_VERSION" -replace \
    -output "$APP/Contents/MacOS/$BIN.sdk" "$APP/Contents/MacOS/$BIN"
  mv "$APP/Contents/MacOS/$BIN.sdk" "$APP/Contents/MacOS/$BIN"
  SDK_METADATA="$(xcrun vtool -show-build "$APP/Contents/MacOS/$BIN")"
  RECORDED_SDKS="$(awk '$1 == "sdk" { print $2 }' <<< "$SDK_METADATA")"
  [[ -n "$RECORDED_SDKS" ]] || { echo "Missing executable SDK metadata for $BIN" >&2; exit 2; }
  while IFS= read -r RECORDED_SDK; do
    [[ "$RECORDED_SDK" == "$SDK_VERSION" ]] || { echo "Unexpected executable SDK for $BIN: $RECORDED_SDK (expected $SDK_VERSION)" >&2; exit 2; }
  done <<< "$RECORDED_SDKS"
  if [[ "${1:-}" == --universal ]]; then
    ARCHITECTURES="$(lipo -archs "$APP/Contents/MacOS/$BIN")"
    [[ "$ARCHITECTURES" == "arm64 x86_64" || "$ARCHITECTURES" == "x86_64 arm64" ]] || {
      echo "Expected a universal binary for $BIN, got: $ARCHITECTURES" >&2; exit 2;
    }
  fi
done

cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
./script/build_media_bridge.sh "${1:-}"

python3 - <<'PY'
import plistlib, json
r = json.load(open('release.json'))
p = {
    'CFBundleExecutable': 'RedmiBudsBar',
    'CFBundleIdentifier': 'build.robin.RedmiBudsBar',
    'CFBundleName': 'Redmi Buds Bar',
    'CFBundlePackageType': 'APPL',
    'CFBundleIconFile': 'AppIcon',
    'CFBundleShortVersionString': r['version'],
    'CFBundleVersion': str(r['build']),
    'LSMinimumSystemVersion': '14.0',
    'LSUIElement': True,
    'NSPrincipalClass': 'NSApplication',
    'NSBluetoothAlwaysUsageDescription': 'Read battery levels and change noise, gesture and sound settings on paired Redmi or Huawei earbuds. Firmware updates are supported for Redmi only.',
    'SUFeedURL': 'https://buds.robin.build/appcast.xml',
    'SUPublicEDKey': 'lqc2rvxIT5NqCBGRHfjswstRg3cepOzdWfnY40e6FyM=',
    'SUEnableAutomaticChecks': True,
    'SUAutomaticallyUpdate': True,
    'SUVerifyUpdateBeforeExtraction': True,
    'SURequireSignedFeed': True,
    'NSHumanReadableCopyright': 'Copyright © 2026 Robin Obermaier. GPL-3.0.',
}
with open('outputs/RedmiBudsBar.app/Contents/Info.plist', 'wb') as f:
    plistlib.dump(p, f)
PY

sign() {
  if [[ "$IDENTITY" == - ]]; then codesign --force --options 0 --sign - "$1"
  else codesign --force --timestamp --options runtime --sign "$IDENTITY" "$1"; fi
}
sign "$APP/Contents/Frameworks/MediaRemoteAdapter.framework"
sign "$APP/Contents/MacOS/RedmiBudsBarWatcher"
sign "$APP/Contents/MacOS/RedmiBudsBarUI"
sign "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "$APP"
