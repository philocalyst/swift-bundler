// swift-tools-version:6.2

import PackageDescription

// Building Xcode projects without Xcode, on swift-build (see README.md).
//
// This is a package of its own because swift-build, which is linked and runs
// in-process, needs macOS 14 and Swift 6.2: SwiftPM checks platform
// requirements across the whole package graph, so Swift Bundler itself
// couldn't depend on it without raising its own requirements.
let package = Package(
  name: "swift-xcodebuild",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "XcodeProjBuild", targets: ["XcodeProjBuild"]),
    .executable(name: "swift-xcodebuild", targets: ["swift-xcodebuild"]),
    .executable(name: "XcodeProjBuilder", targets: ["XcodeProjBuilder"]),
  ],
  dependencies: [
    .package(name: "swift-bundler", path: ".."),
    // swift-6.4.2-RELEASE. swift-build's tags aren't semantic versions, and it
    // depends on branches of its sibling packages, so pin a revision.
    .package(
      url: "https://github.com/swiftlang/swift-build",
      revision: "2d847030c63961cb1cf8cbb6ad2bc7245fdfeb09"
    ),
    .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.1"),
    .package(url: "https://github.com/tuist/XcodeProj", from: "8.16.0"),
    .package(url: "https://github.com/kylef/PathKit", from: "1.0.1"),
  ],
  targets: [
    // An Encodable model of swift-build's PIF, keyed by swift-build's own
    // PIF key constants.
    .target(
      name: "SwiftBuildPIF",
      dependencies: [.product(name: "SWBProtocol", package: "swift-build")]
    ),
    // Translates Xcode projects/workspaces into PIF and builds them with an
    // in-process swift-build.
    .target(
      name: "XcodeProjBuild",
      dependencies: [
        "SwiftBuildPIF",
        .product(name: "SwiftBuild", package: "swift-build"),
        .product(name: "SWBBuildService", package: "swift-build"),
        .product(
          name: "XcodeProj",
          package: "XcodeProj",
          condition: .when(platforms: [.macOS, .linux])
        ),
        .product(
          name: "PathKit",
          package: "PathKit",
          condition: .when(platforms: [.macOS, .linux])
        ),
      ]
    ),
    .executableTarget(
      name: "swift-xcodebuild",
      dependencies: [
        "XcodeProjBuild",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ]
    ),
    .executableTarget(
      name: "XcodeProjBuilder",
      dependencies: [
        "XcodeProjBuild",
        .product(name: "SwiftBundlerBuilders", package: "swift-bundler"),
      ]
    ),
    .testTarget(
      name: "XcodeProjBuildTests",
      dependencies: [
        "XcodeProjBuild",
        "SwiftBuildPIF",
        .product(name: "SwiftBuild", package: "swift-build"),
      ],
      resources: [.copy("Fixtures")]
    ),
  ]
)
