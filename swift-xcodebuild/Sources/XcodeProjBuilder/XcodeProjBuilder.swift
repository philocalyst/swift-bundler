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
    case failedToListDirectory(URL, cause: any Swift.Error)
    case noContainer(URL)
    case ambiguousContainer([String])
    case noSuchProduct(String, available: [String])
    case missingProducts([String])
    case invalidEnvironment(variable: String, value: String, expected: [String])

    var description: String {
      switch self {
        case .failedToListDirectory(let directory, let cause):
          "Failed to list '\(directory.path)': \(cause)"
        case .invalidEnvironment(let variable, let value, let expected):
          "\(variable)='\(value)' isn't one of \(expected.joined(separator: ", "))"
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

  /// Builder configurations can't carry options yet, so translation options
  /// come from the environment, which builders inherit from Swift Bundler:
  ///
  /// - `XCODEPROJ_BUILDER_METAL_SOURCES`: `compile` (default) or `copy`.
  static func translationOptions(
    _ environment: [String: String]
  ) throws(Error) -> XcodeProjTranslator.Options {
    var options = XcodeProjTranslator.Options()
    let variable = "XCODEPROJ_BUILDER_METAL_SOURCES"
    if let value = environment[variable], !value.isEmpty {
      guard let metalSources = XcodeProjTranslator.Options.MetalSources(rawValue: value) else {
        let expected = XcodeProjTranslator.Options.MetalSources.allCases.map(\.rawValue)
        throw .invalidEnvironment(variable: variable, value: value, expected: expected)
      }
      options.metalSources = metalSources
    }
    return options
  }

  static func build(_ context: some BuilderContext) async throws -> BuilderResult {
    let sources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let container = try findContainer(in: sources)
    let translation = try translationOptions(ProcessInfo.processInfo.environment)
    let translated = try XcodeBuild.translate(container, options: translation)
    let project = translated.projects.first

    var options = XcodeBuild.Options(
      container: container,
      derivedDataPath: context.buildDirectory.appendingPathComponent("DerivedData")
    )
    options.translation = translation
    let targets = try context.requestedProducts.map { (product) throws(Error) in
      try target(producing: product, in: translated)
    }
    // Swift Bundlers that predate `requestedProducts` send none. Test bundles
    // need Xcode (XCTest), and are never what an app depends on.
    options.targets = targets.isEmpty ? .allExceptTests : .named(targets)
    // Swift Bundler's `debug`/`release` against Xcode's `Debug`/`Release`.
    options.configuration = context.configuration.flatMap { requested in
      project?.configurations.first { $0.lowercased() == requested.lowercased() }
    }
    if let platform = context.platform, let sdk = sdk(forPlatform: platform) {
      options.sdk = sdk.name
      options.sdkVariant = sdk.variant
    } else if context.platform == nil {
      print(
        "warning: this Swift Bundler doesn't pass the target platform to builders; using the project's SDK"
      )
    }
    options.architectures = context.architectures
    // Swift Bundler signs the finished app (including embedded frameworks).
    options.overrides["CODE_SIGNING_ALLOWED"] = "NO"
    // Swift Bundler only embeds libraries and frameworks whose install names
    // are `@rpath/…`, but projects often give them other install names
    // (`@executable_path/../Frameworks`, `/Library/Frameworks`, …).
    options.overrides["DYLIB_INSTALL_NAME_BASE"] = "@rpath"

    let result = try await XcodeBuild.run(options, translated: translated) { print($0) }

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
  static func findContainer(in directory: URL) throws(Error) -> URL {
    let entries: [String]
    do {
      entries = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    } catch {
      throw .failedToListDirectory(directory, cause: error)
    }
    for pathExtension in ["xcworkspace", "xcodeproj"] {
      let candidates = entries.filter { ($0 as NSString).pathExtension == pathExtension }
      if candidates.count == 1 {
        return directory.appendingPathComponent(candidates[0])
      } else if candidates.count > 1 {
        throw .ambiguousContainer(candidates)
      }
    }
    throw .noContainer(directory)
  }

  /// The target producing `product`: a target of that name, or one whose
  /// product file is named after it (`libFoo.dylib`, `Foo.framework`, …).
  static func target(producing product: String, in workspace: TranslatedWorkspace) throws(Error) -> String {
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
      throw .noSuchProduct(product, available: targets.map(\.name))
    }
    return byProduct.name
  }

  /// The SDK (and SDK variant) for a Swift Bundler platform name; `nil`
  /// leaves it to the project.
  static func sdk(forPlatform platform: String) -> (name: String, variant: String?)? {
    switch platform {
      case "macOS": ("macosx", nil)
      // As Xcode builds for "My Mac (Mac Catalyst)" destinations.
      case "macCatalyst": ("macosx", "iosmac")
      case "iOS": ("iphoneos", nil)
      case "iOSSimulator": ("iphonesimulator", nil)
      case "tvOS": ("appletvos", nil)
      case "tvOSSimulator": ("appletvsimulator", nil)
      case "visionOS": ("xros", nil)
      case "visionOSSimulator": ("xrsimulator", nil)
      case "linux": ("linux", nil)
      case "windows": ("windows", nil)
      case "android": ("android", nil)
      default: nil
    }
  }
}
