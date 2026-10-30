#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$ROOT_DIR/dist/MacTranslator.app"
CONTENTS_DIR="$APP_DIR/Contents"
ARM_BUILD_DIR="$ROOT_DIR/.build-arm64"
INTEL_BUILD_DIR="$ROOT_DIR/.build-x86_64"
SDK_ARGS=()
if [[ -n "${MAC_TRANSLATOR_SDK:-}" ]]; then
  if [[ ! -d "$MAC_TRANSLATOR_SDK" ]]; then
    echo "SDK not found: $MAC_TRANSLATOR_SDK" >&2
    exit 1
  fi
  SDK_ARGS=(--sdk "$MAC_TRANSLATOR_SDK")
fi

swift build \
  -c release \
  "${SDK_ARGS[@]}" \
  --package-path "$ROOT_DIR" \
  --scratch-path "$ARM_BUILD_DIR" \
  --triple arm64-apple-macosx14.0 \
  --product MacTranslator
swift build \
  -c release \
  "${SDK_ARGS[@]}" \
  --package-path "$ROOT_DIR" \
  --scratch-path "$INTEL_BUILD_DIR" \
  --triple x86_64-apple-macosx14.0 \
  --product MacTranslator

ARM_BIN_DIR="$(swift build \
  -c release \
  "${SDK_ARGS[@]}" \
  --package-path "$ROOT_DIR" \
  --scratch-path "$ARM_BUILD_DIR" \
  --triple arm64-apple-macosx14.0 \
  --show-bin-path)"
INTEL_BIN_DIR="$(swift build \
  -c release \
  "${SDK_ARGS[@]}" \
  --package-path "$ROOT_DIR" \
  --scratch-path "$INTEL_BUILD_DIR" \
  --triple x86_64-apple-macosx14.0 \
  --show-bin-path)"

if [[ ! -f "$ARM_BIN_DIR/MacTranslator" || ! -f "$INTEL_BIN_DIR/MacTranslator" ]]; then
  echo "SwiftPM did not produce both MacTranslator binaries" >&2
  exit 1
fi

if [[ -d "$APP_DIR" ]]; then
  rm -R "$APP_DIR"
fi

mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"
lipo -create \
  "$ARM_BIN_DIR/MacTranslator" \
  "$INTEL_BIN_DIR/MacTranslator" \
  -output "$CONTENTS_DIR/MacOS/MacTranslator"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$CONTENTS_DIR/Resources/AppIcon.icns"

codesign --force --deep --sign - "$APP_DIR"

echo "$APP_DIR"
