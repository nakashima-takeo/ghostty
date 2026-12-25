// swift-tools-version: 6.0
import PackageDescription

// check.sh は、検証する 2 つの zip をこのディレクトリへ置く。verify のリンク設定は、Orbe の linkerSettings と同じフレームワーク・ライブラリに、
// Orbe では他の依存が持ち込む IOSurface・UniformTypeIdentifiers を足したもの。
let package = Package(
  name: "GhosttyKitVerify",
  platforms: [.macOS(.v14)],
  targets: [
    .binaryTarget(name: "GhosttyKit", path: "GhosttyKit.zip"),
    .binaryTarget(name: "GhosttyVt", path: "GhosttyVt.zip"),
    .executableTarget(
      name: "verify",
      dependencies: ["GhosttyKit", "GhosttyVt"],
      linkerSettings: [
        .linkedFramework("AppKit"),
        .linkedFramework("Metal"),
        .linkedFramework("MetalKit"),
        .linkedFramework("CoreText"),
        .linkedFramework("CoreGraphics"),
        .linkedFramework("QuartzCore"),
        .linkedFramework("CoreVideo"),
        .linkedFramework("Carbon"),
        .linkedFramework("JavaScriptCore"),
        .linkedFramework("IOSurface"),
        .linkedFramework("UniformTypeIdentifiers"),
        .linkedLibrary("stdc++"),
      ]
    ),
    // Orbe の端末ホストは、GhosttyKit も追加のフレームワークも使わずに GhosttyVt をリンクする。
    .executableTarget(name: "verify-vt", dependencies: ["GhosttyVt"]),
  ]
)
