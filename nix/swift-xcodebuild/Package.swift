// swift-tools-version:6.2

import PackageDescription

// The swift-xcodebuild command alone, for Nix. Unlike swift-xcodebuild's own
// manifest, it leaves out the Swift Bundler builder (and with it Swift
// Bundler's dependency graph), and takes swift-build and the packages it
// shares with swift-build (swift-argument-parser) prebuilt from nixpkgs,
// whose modules and libraries the Nix build puts on the search paths.
let package = Package(
  name: "swift-xcodebuild",
  platforms: [.macOS(.v14)],
  dependencies: [
    .package(url: "https://github.com/tuist/XcodeProj", from: "8.16.0"),
    .package(url: "https://github.com/kylef/PathKit", from: "1.0.1"),
  ],
  targets: [
    .target(name: "SwiftBuildPIF"),
    .target(
      name: "XcodeProjBuild",
      dependencies: [
        "SwiftBuildPIF",
        .product(name: "XcodeProj", package: "XcodeProj"),
        .product(name: "PathKit", package: "PathKit"),
      ]
    ),
    .executableTarget(
      name: "swift-xcodebuild",
      dependencies: ["XcodeProjBuild"]
    ),
  ]
)
