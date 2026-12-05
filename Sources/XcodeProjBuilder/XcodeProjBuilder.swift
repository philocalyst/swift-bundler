import Foundation
import SwiftBundlerBuilders
import XcodeProjBuild

/// A Swift Bundler builder for subprojects that are Xcode projects:
///
/// ```toml
/// [builders.xcodeproj]
/// product = "XcodeProjBuilder"
/// kind = "wholeProject"
///
/// [projects.syphon]
/// source = "git(https://github.com/Syphon/Syphon-Framework)"
/// revision = "..."
/// builder = "xcodeproj"
/// products.Syphon = { type = "framework" }
/// ```
///
/// Each requested product names a target (or a target's product). They're
/// built with swift-build for the platform, architectures and configuration
/// Swift Bundler is building for, and copied to the top of the build
/// directory, where Swift Bundler collects them.
@main
struct XcodeProjBuilder: Builder {
  enum Error: Swift.Error, CustomStringConvertible {
    case noContainer(URL)
    case ambiguousContainer([String])
    case noSuchProduct(String, available: [String])
    case missingProducts([String])

    var description: String {
      switch self {
        case .noContainer(let directory):
          "No .xcworkspace or .xcodeproj in '\(directory.path)'"
        case .ambiguousContainer(let candidates):
          "Multiple Xcode containers to choose from: \(candidates.joined(separator: ", "))"
        case .noSuchProduct(let product, let available):
          "No target builds a product named '\(product)'. Targets: \(available.joined(separator: ", "))"
        case .missingProducts(let targets):
          "swift-build reported success but didn't produce products for: \(targets.joined(separator: ", "))"
      }
    }
  }

  static func build(_ context: some BuilderContext) async throws -> BuilderResult {
    let sources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let container = try findContainer(in: sources)
    let translated = try XcodeBuild.translate(container)
    let project = translated.projects.first

    var options = XcodeBuild.Options(
      container: container,
      derivedDataPath: context.buildDirectory.appendingPathComponent("DerivedData")
    )
    let targets = try context.requestedProducts.map { try target(producing: $0, in: translated) }
    options.targets = targets.isEmpty ? .all : .named(targets)
    // Swift Bundler's `debug`/`release` against Xcode's `Debug`/`Release`.
    options.configuration = context.configuration.flatMap { requested in
      project?.configurations.first { $0.lowercased() == requested.lowercased() }
    }
    options.sdk = context.platform.flatMap(sdk(forPlatform:))
    if context.platform == nil {
      print("warning: this Swift Bundler doesn't pass the target platform to builders; using the project's SDK")
    }
    options.architectures = context.architectures
    // Swift Bundler signs the finished app (including embedded frameworks).
    options.overrides["CODE_SIGNING_ALLOWED"] = "NO"

    let result = try XcodeBuild.run(options, translated: translated) { print($0) }

    let built = Set(result.products.map(\.target))
    let missing = targets.filter { !built.contains($0) }
    guard missing.isEmpty else { throw Error.missingProducts(missing) }

    for location in try XcodeBuild.copy(result.products, to: context.buildDirectory) {
      print("Built \(location.lastPathComponent)")
    }
    return BuilderResult()
  }

  /// The workspace or project at the top of the sources, preferring a
  /// workspace (as xcodebuild does).
  static func findContainer(in directory: URL) throws -> URL {
    let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    for pathExtension in ["xcworkspace", "xcodeproj"] {
      let candidates = entries.filter { ($0 as NSString).pathExtension == pathExtension }
      if candidates.count == 1 {
        return directory.appendingPathComponent(candidates[0])
      } else if candidates.count > 1 {
        throw Error.ambiguousContainer(candidates)
      }
    }
    throw Error.noContainer(directory)
  }

  /// The target producing `product`: a target of that name, or one whose
  /// product file is named after it (`libFoo.dylib`, `Foo.framework`, …).
  static func target(producing product: String, in workspace: TranslatedWorkspace) throws -> String {
    let targets = workspace.allTargets
    if let target = targets.first(where: { $0.name == product }) {
      return target.name
    }
    let byProduct = targets.first { target in
      guard let file = target.productFileName else { return false }
      let base = (file as NSString).deletingPathExtension
      return base == product || base == "lib\(product)"
    }
    guard let byProduct else {
      throw Error.noSuchProduct(product, available: targets.map(\.name))
    }
    return byProduct.name
  }

  /// The SDK for a Swift Bundler platform name; `nil` leaves it to the project.
  static func sdk(forPlatform platform: String) -> String? {
    switch platform {
      case "macOS": "macosx"
      case "iOS": "iphoneos"
      case "iOSSimulator": "iphonesimulator"
      case "tvOS": "appletvos"
      case "tvOSSimulator": "appletvsimulator"
      case "visionOS": "xros"
      case "visionOSSimulator": "xrsimulator"
      case "linux": "linux"
      case "windows": "windows"
      case "android": "android"
      default: nil
    }
  }
}
