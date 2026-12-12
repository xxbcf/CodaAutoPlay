#!/bin/bash
# 在本机 macOS 或 GitHub Actions 的 macOS runner 上编译 CodaAutoPlay.dylib
set -euo pipefail

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
MIN_IOS="16.0"
OUTPUT="CodaAutoPlay.dylib"

echo "SDK: $SDK_PATH"
echo "min iOS: $MIN_IOS"

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -miphoneos-version-min="$MIN_IOS" \
  -isysroot "$SDK_PATH" \
  -fobjc-arc \
  -O2 \
  -Wall \
  -dynamiclib \
  -install_name "@executable_path/Frameworks/$OUTPUT" \
  -framework Foundation \
  -framework AVFoundation \
  -framework UIKit \
  -o "$OUTPUT" \
  CodaAutoPlay.m

# 注入到已签名的 App 里后会被整体重签，这里先做一次 ad-hoc 签名，
# 保证 dylib 本身在文件系统上是合法的 Mach-O 可执行体。
codesign --force --sign - "$OUTPUT"

echo "---- built ----"
file "$OUTPUT"
otool -L "$OUTPUT"
shasum -a 256 "$OUTPUT"