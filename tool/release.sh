#!/usr/bin/env bash
# Builds the release: checks and tests first, then the Play Store bundle, APKs
# for direct install, and the iOS app (unsigned). Everything goes to dist/.
#
#   tool/release.sh            # all of it
#   tool/release.sh --no-ios   # skip iOS (e.g. not on a Mac)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(grep '^version:' pubspec.yaml | awk '{print $2}')
OUT="dist/$VERSION"
SYMBOLS="$OUT/symbols"   # needed to read crash stack traces; keep them

step() { printf '\n== %s\n' "$1"; }

step "Checks"
dart format --output=none --set-exit-if-changed lib test tool
flutter analyze
flutter test

if [ -f android/key.properties ]; then
  echo "Signing with the upload key from android/key.properties."
else
  echo "WARNING: android/key.properties not found; signing with the debug key."
  echo "         Fine for testing, but the Play Store will not accept it."
fi

FLAGS=(--release --obfuscate "--split-debug-info=$SYMBOLS")

step "Android App Bundle (Play Store)"
flutter build appbundle "${FLAGS[@]}"

step "Android APKs (direct install)"
flutter build apk "${FLAGS[@]}" --split-per-abi

mkdir -p "$OUT"
cp build/app/outputs/bundle/release/app-release.aab "$OUT/queue_system-$VERSION.aab"
for abi in arm64-v8a armeabi-v7a x86_64; do
  cp "build/app/outputs/flutter-apk/app-$abi-release.apk" "$OUT/queue_system-$VERSION-$abi.apk"
done

if [ "${1:-}" != "--no-ios" ] && [ "$(uname)" = Darwin ]; then
  step "iOS (unsigned; sign and upload from Xcode)"
  flutter build ios "${FLAGS[@]}" --no-codesign
fi

step "Done"
(cd "$OUT" && ls -l *.aab *.apk | awk '{printf "%8.1f MB  %s\n", $5/1000000, $9}' && shasum -a 256 *.aab *.apk > SHA256SUMS)
echo "Output: $OUT (checksums in SHA256SUMS, debug symbols in symbols/)"
