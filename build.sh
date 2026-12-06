#!/bin/bash
# 编译 WCFavGroups.dylib（工具链已持久化在本目录 toolchain/，环境重置也不怕）
set -e
cd "$(dirname "$0")"
TC="$PWD/toolchain"
SDK="$PWD/sdks/iPhoneOS16.5.sdk"
if [ -x "$TC/bin/clang" ]; then
  export LD_LIBRARY_PATH="$TC/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  CLANG="$TC/bin/clang"; LLD="$TC/bin/ld64.lld"
else
  CLANG=clang; LLD=/usr/lib/llvm-18/bin/ld64.lld
fi
"$CLANG" -target arm64-apple-ios14.0 -isysroot "$SDK" \
  -fobjc-arc -fblocks -O2 -dynamiclib WCFavGroups.m -o WCFavGroups.dylib \
  -framework UIKit -framework Foundation -framework CoreGraphics \
  -install_name @rpath/WCFavGroups.dylib \
  -fuse-ld="$LLD" -Wl,-platform_version,ios,14.0,16.5 -Wl,-arch,arm64 -Wl,-adhoc_codesign
echo "OK: $(file WCFavGroups.dylib)"
