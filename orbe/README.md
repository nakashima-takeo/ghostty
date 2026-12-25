# orbe/

[Orbe](https://github.com/nakashima-takeo/orbe) が SwiftPM の binaryTarget で取り込む `GhosttyKit.zip` と `GhosttyVt.zip` を作る包装。`main` で上流と違うのは、このディレクトリと `.github/workflows/orbe-ghosttykit.yml` だけ。ghostty のソースの改造は、改造ごとのブランチが持つ。

## 中身

どちらも ReleaseFast・arm64 で、1 回のビルドから作る。ルートに、共通の `NOTICE` と `licenses/` を持つ。

- `GhosttyKit.zip`: 描画まで行う端末。`GhosttyKit.xcframework/`、`share/{ghostty,terminfo}/`、`fonts/`（JetBrains Mono Nerd Font 4 本）。
- `GhosttyVt.zip`: 画面を持たない端末（libghostty-vt）。`GhosttyVt.xcframework/`。GhosttyKit と同じ実行ファイルにリンクできるよう、公開するシンボルを C API に絞っている。GhosttyKit がなくても、追加のフレームワーク・ライブラリを指定しなくても、単独でリンクできる。

## ファイル

- `build.sh <ghostty のソース> <出力する GhosttyKit.zip> [追加の zig build 引数…]`: 焼いて zip にする唯一の手順。`GhosttyVt.zip` は同じフォルダーに出る。HEAD にタグが付いたソースは受け付けない。
- `verify/check.sh <GhosttyKit.zip> <GhosttyVt.zip> <SHA>`: 公開前の自己検証（構成・シンボルの重なり・両方をリンクした起動・GhosttyVt だけをリンクした起動・版）。
- `NOTICE`・`licenses/`: zip の中身の帰属。Orbe の `NOTICE`・`licenses/` と対で追随する。

## 公開

tag を打って workflow を起動し、Orbe の Package.swift を書き換える手順は、Orbe の [docs/guides/build.md](https://github.com/nakashima-takeo/orbe/blob/main/docs/guides/build.md) の「pin を進める」が持つ。Release `ghosttykit-<SHA>` は一度出したら差し替えない。

## 上流の追従

```bash
git fetch upstream && git merge upstream/main && git push origin main
orbe/disable-upstream-workflows.sh
```

GitHub の「Sync fork」は使わない。
