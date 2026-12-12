#!/bin/bash
# 在本机 macOS 或 GitHub Actions / Codemagic 的 macOS runner 上编译 CodaAutoPlay dylib
#
#   ./build.sh                  用仓库根 VERSION 里的版本号
#   VERSION=1.3.0 ./build.sh    临时指定版本号
#
# 产物文件名带版本号：CodaAutoPlay-v<版本>.dylib
# 里面的 install_name 也带版本号，注入路径请与文件名保持一致。
set -euo pipefail

cd "$(dirname "$0")"

if [ -z "${VERSION:-}" ]; then
  VERSION="$(tr -d ' \t\r\n' < VERSION)"
fi
if [ -z "$VERSION" ]; then
  echo "读不到版本号：请在仓库根放一个 VERSION 文件，或用 VERSION=x.y.z ./build.sh"
  exit 1
fi

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
MIN_IOS="16.0"
OUTPUT="CodaAutoPlay-v${VERSION}.dylib"

echo "版本: $VERSION"
echo "SDK: $SDK_PATH"
echo "min iOS: $MIN_IOS"

rm -f CodaAutoPlay.dylib "CodaAutoPlay-v"*.dylib

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -miphoneos-version-min="$MIN_IOS" \
  -isysroot "$SDK_PATH" \
  -fobjc-arc \
  -O2 \
  -Wall \
  -DCAP_VERSION=\"$VERSION\" \
  -DCAP_MERGED=1 \
  -dynamiclib \
  -install_name "@executable_path/Frameworks/$OUTPUT" \
  -framework Foundation \
  -framework AVFoundation \
  -framework UIKit \
  -framework CoreGraphics \
  -framework MediaPlayer \
  -o "$OUTPUT" \
  CodaAutoPlay.m CodaTweak.m

# 注入到已签名的 App 里后会被整体重签，这里先做一次 ad-hoc 签名，
# 保证 dylib 本身在文件系统上是合法的 Mach-O 可执行体。
codesign --force --sign - "$OUTPUT"

echo "---- built ----"
file "$OUTPUT"
otool -L "$OUTPUT"
shasum -a 256 "$OUTPUT"