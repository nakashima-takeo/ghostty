#!/usr/bin/env bash
# 公開する前の GhosttyKit.zip と GhosttyVt.zip を確かめる。ルートの構成・NOTICE が指すライセンス全文・公開するシンボルの重なり・両方をリンクした起動と GhosttyVt だけをリンクした起動・焼いた版（ReleaseFast と、両方に共通する ghostty の SHA）。
# 使い方: orbe/verify/check.sh <GhosttyKit.zip> <GhosttyVt.zip> <焼いた ghostty の 40 桁 SHA>
set -euo pipefail

[ $# -eq 3 ] || { echo "使い方: $0 <GhosttyKit.zip> <GhosttyVt.zip> <焼いた ghostty の 40 桁 SHA>" >&2; exit 2; }
HERE="$(cd "$(dirname "$0")" && pwd)"
KIT_ZIP="$1"
VT_ZIP="$2"
SHA="$3"
fail() { echo "エラー: $*" >&2; exit 1; }

check_entries() {
  local ZIP="$1" ENTRIES ENTRY
  shift
  ENTRIES="$(zipinfo -1 "$ZIP")"
  for ENTRY in "$@" NOTICE licenses/ghostty-LICENSE.txt \
    $(unzip -p "$ZIP" NOTICE | grep -oE 'licenses/[A-Za-z0-9._-]+\.txt' | sort -u); do
    grep -qxF "$ENTRY" <<<"$ENTRIES" || fail "$(basename "$ZIP") に $ENTRY が無い"
  done
}
check_entries "$KIT_ZIP" GhosttyKit.xcframework/Info.plist share/ghostty/shell-integration/ share/terminfo/78/xterm-ghostty \
  fonts/JetBrainsMonoNerdFont-{Regular,Bold,Italic,BoldItalic}.ttf
check_entries "$VT_ZIP" GhosttyVt.xcframework/Info.plist

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH" "$HERE/GhosttyKit.zip" "$HERE/GhosttyVt.zip"' EXIT

symbols() {
  unzip -q "$2" "$1.xcframework/*" -d "$SCRATCH"
  nm -gjU "$SCRATCH/$1.xcframework"/*/*.a 2>/dev/null | grep '^_' | sort -u > "$SCRATCH/$1.txt"
  [ -s "$SCRATCH/$1.txt" ] || fail "$1 の公開するシンボルを読めない"
}
symbols GhosttyKit "$KIT_ZIP"
symbols GhosttyVt "$VT_ZIP"
SHARED="$(comm -12 "$SCRATCH/GhosttyKit.txt" "$SCRATCH/GhosttyVt.txt")"
[ -z "$SHARED" ] || fail "2 つのライブラリが公開するシンボルが重なる: $(paste -sd ' ' - <<<"$SHARED")"

cp "$KIT_ZIP" "$HERE/GhosttyKit.zip"
cp "$VT_ZIP" "$HERE/GhosttyVt.zip"
for BUILD_SYSTEM in native swiftbuild; do
  ARGS=(--package-path "$HERE" --scratch-path "$SCRATCH/$BUILD_SYSTEM" --build-system "$BUILD_SYSTEM")
  swift build "${ARGS[@]}"
  BIN="$(swift build "${ARGS[@]}" --show-bin-path)"
  OUT="$("$BIN/verify")"
  echo "$OUT"
  HASHES=()
  for LIB in kit vt; do
    grep -qxF "$LIB.build_mode=ReleaseFast" <<<"$OUT" || fail "$LIB が ReleaseFast で焼かれていない"
    HASH="$(sed -n "s/^$LIB\.version=.*+\([0-9a-f]*\)\$/\1/p" <<<"$OUT")"
    [ "${#HASH}" -ge 7 ] && [[ "$SHA" == "$HASH"* ]] || fail "$LIB の版の SHA ($HASH) が $SHA と合わない"
    HASHES+=("$HASH")
  done
  [ "${HASHES[0]}" = "${HASHES[1]}" ] || fail "kit と vt の版の SHA が一致しない (${HASHES[*]})"
  grep -qxF "vt.cursor_x=3" <<<"$OUT" || fail "VT ライブラリの端末が、書き込んだ 3 文字を反映しない"
  VT_OUT="$("$BIN/verify-vt")"
  echo "$VT_OUT"
  grep -qxE "vt\.snapshot_size=[1-9][0-9]*" <<<"$VT_OUT" || fail "GhosttyVt だけをリンクした実行ファイルが、snapshot を書き出せない"
done
echo "==> OK"
