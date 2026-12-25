#!/usr/bin/env bash
# Orbe 向けの GhosttyKit.zip と、同じフォルダーの GhosttyVt.zip を作る。ghostty のソースを焼き、zip ごとに xcframework とライセンス表記を詰める。GhosttyKit.zip には share とフォントも入る。
# 使い方: orbe/build.sh <ghostty のソース> <出力する GhosttyKit.zip> [追加の zig build 引数…]
# zig は PATH 上のものを使う（版はソースの build.zig.zon の minimum_zig_version に合わせる）。
set -euo pipefail

[ $# -ge 2 ] || { echo "使い方: $0 <ghostty のソース> <出力する GhosttyKit.zip> [追加の zig build 引数…]" >&2; exit 2; }
PACK="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$1" && pwd)"
mkdir -p "$(dirname "$2")"
OUT="$(cd "$(dirname "$2")" && pwd)"
KIT_ZIP="$OUT/$(basename "$2")"
VT_ZIP="$OUT/GhosttyVt.zip"
shift 2

# ghostty の build は HEAD に付いたタグを全てリリースの版（vX.Y.Z）とみなし、違えば panic する。
# この fork の Release タグ（ghosttykit-<SHA>）は焼いたコミットそのものに付くので、取ってきていれば先に止める。
if TAG="$(git -C "$SRC" describe --exact-match --tags 2>/dev/null)" && [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "エラー: $SRC の HEAD にタグ $TAG が付いていて ghostty の build が止まる。--no-tags で取るか、手元のタグを消せ" >&2
  exit 1
fi

# VT ライブラリの版にはコミットが入らないので、GhosttyKit と同じように添える。
LIB_VERSION="$(sed -n 's/^const lib_version = "\(.*\)";$/\1/p' "$SRC/build.zig")+$(git -C "$SRC" rev-parse --short HEAD)"
(cd "$SRC" && zig build -Demit-xcframework=true -Dxcframework-target=native -Doptimize=ReleaseFast -Demit-macos-app=false \
  -Dlib-version-string="$LIB_VERSION" "$@")

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 部品のライセンス表記を添えて zip にする。VT ライブラリの部品は GhosttyKit の一部なので、表記は 2 つの zip で同じものを使う。
pack() {
  local STAGE="$WORK/$1"
  cp "$PACK/NOTICE" "$STAGE/NOTICE"
  cp -R "$PACK/licenses" "$STAGE/licenses"
  cp "$SRC/LICENSE" "$STAGE/licenses/ghostty-LICENSE.txt"
  rm -f "$2"
  (cd "$STAGE" && zip -qrX "$2" .)
  echo "==> $2"
}

KIT="$WORK/GhosttyKit"
mkdir -p "$KIT/share" "$KIT/fonts"
cp -R "$SRC/macos/GhosttyKit.xcframework" "$KIT/GhosttyKit.xcframework"
# swiftbuild は 2 つの xcframework のヘッダーを 1 つのフォルダーに集める。umbrella は同じフォルダーの下をすべて自分のものとみなすので、
# そのままだと VT ライブラリのヘッダーまで GhosttyKit のものになり、GhosttyVt から見えなくなる。
sed -i '' 's/umbrella header "ghostty.h"/header "ghostty.h"/' "$KIT/GhosttyKit.xcframework"/*/Headers/module.modulemap
cp -R "$SRC/zig-out/share/ghostty" "$KIT/share/ghostty"
cp -R "$SRC/zig-out/share/terminfo" "$KIT/share/terminfo"
for STYLE in Regular Bold Italic BoldItalic; do
  cp "$SRC/src/font/res/JetBrainsMonoNerdFont-$STYLE.ttf" "$KIT/fonts/"
done
pack GhosttyKit "$KIT_ZIP"

# VT ライブラリは GhosttyKit と同じ関数を多く含み、そのままでは両方をリンクしたときに重複する。
# 1 つのオブジェクトにまとめ、公開するシンボルを C API（dylib が公開するもののうち、内部の補助関数を除いたもの）に絞る。
VT="$WORK/GhosttyVt"
LIB="$SRC/zig-out/lib/libghostty-vt"
HEADERS="$WORK/vt-headers"
mkdir -p "$VT" "$HEADERS/GhosttyVt"
nm -gjU "$LIB.dylib" | grep -vE '^_ghostty_(simd|hwy)_' > "$WORK/exports.txt"
read -r MINOS SDK < <(vtool -show-build "$LIB.dylib" | awk '$1 == "minos" { MINOS = $2 } $1 == "sdk" { print MINOS, $2 }')
xcrun ld -r -arch arm64 -platform_version macos "$MINOS" "$SDK" -exported_symbols_list "$WORK/exports.txt" \
  -all_load "$LIB.a" -o "$WORK/ghostty-vt.o"
xcrun libtool -static -o "$WORK/libghostty-vt.a" "$WORK/ghostty-vt.o"
cp -R "$SRC/zig-out/include/ghostty" "$HEADERS/ghostty"
# Headers の直下に置くと、swiftbuild が GhosttyKit の module.modulemap と同じ場所へ書き出そうとして失敗する。
cat > "$HEADERS/GhosttyVt/module.modulemap" <<'MODULEMAP'
module GhosttyVt {
    header "../ghostty/vt.h"
    export *
}
MODULEMAP
xcodebuild -create-xcframework -library "$WORK/libghostty-vt.a" -headers "$HEADERS" -output "$VT/GhosttyVt.xcframework" >/dev/null
pack GhosttyVt "$VT_ZIP"
