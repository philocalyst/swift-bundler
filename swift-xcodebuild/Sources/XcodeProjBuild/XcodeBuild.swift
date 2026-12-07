import Foundation
import SwiftBuild
import SwiftBuildPIF

/// Builds targets of an Xcode project or workspace with swift-build: the
/// pipeline behind both `swift-xcodebuild` and the Swift Bundler builder.
public enum XcodeBuild {
  public enum TargetSelection: Sendable, Hashable {
    /// Xcode's default: the first target of the first project.
    case `default`
    case named([String])
    case scheme(String)
    case all
    /// Every target except unit and UI test bundles, which need Xcode's
    /// XCTest to build.
    case allExceptTests
  }

  /// The xcodebuild actions swift-build can perform (`clean` is the caller's
  /// business). `docbuild` isn't one: it needs DocC, which ships with Xcode.
  public enum Action: String, Sendable, Hashable, CaseIterable {
    case build, install, installhdrs, installapi, analyze
  }

  /// Where builds put products and intermediates.
  public enum BuildLocations: Sendable, Hashable {
    /// Under the derived data directory, as Xcode does.
    case derivedData
    /// Where each project's `SYMROOT` and `OBJROOT` say (by default `build`
    /// next to the project), as xcodebuild does without `-derivedDataPath`.
    /// CMake's Xcode generator relies on this to find what it built.
    case projectSettings
  }

  public struct Options: Sendable {
    public var container: URL
    public var targets: TargetSelection = .default
    /// Defaults to the project's default configuration.
    public var configuration: String?
    public var action: Action = .build
    /// `SDKROOT`, e.g. `macosx`.
    public var sdk: String?
    /// `SDK_VARIANT`, e.g. `iosmac` for Mac Catalyst.
    public var sdkVariant: String?
    /// Sets `ARCHS` (and disables `ONLY_ACTIVE_ARCH`).
    public var architectures: [String] = []
    /// The equivalent of `NAME=value` arguments to xcodebuild.
    public var overrides: [String: String] = [:]
    /// swift-build's own state (module caches, the PIF), and products and
    /// intermediates unless `buildLocations` says otherwise.
    public var derivedDataPath: URL
    public var buildLocations: BuildLocations = .derivedData
    /// How many tasks run at once; by default, one per CPU.
    public var jobs: Int?
    /// The toolchain to build with; by default, the one whose `swiftc` is on
    /// `PATH`.
    public var toolchain: Toolchain?
    public var verbose = false
    /// How the project is translated (e.g. Metal source handling).
    public var translation = XcodeProjTranslator.Options()

    public init(container: URL, derivedDataPath: URL) {
      self.container = container
      self.derivedDataPath = derivedDataPath
    }
  }

  public struct BuiltProduct: Sendable, Hashable {
    public var target: String
    public var productType: String?
    public var location: URL
  }

  public struct BuildResult: Sendable {
    public var configuration: String
    public var products: [BuiltProduct]
    public var diagnostics: [Diagnostic]
  }

  static let testProductTypes: Set<String> = [
    "com.apple.product-type.bundle.unit-test",
    "com.apple.product-type.bundle.ui-testing",
  ]

  /// Resolves a target selection against a translated workspace.
  public static func select(
    _ selection: TargetSelection,
    in workspace: TranslatedWorkspace
  ) throws(Error) -> [TranslatedWorkspace.TargetSummary] {
    let all = workspace.allTargets
    switch selection {
      case .all:
        guard !all.isEmpty else { throw .noTargets }
        return all
      case .allExceptTests:
        let targets = all.filter { !testProductTypes.contains($0.productType ?? "") }
        guard !targets.isEmpty else { throw .noTargets }
        return targets
      case .default:
        guard let first = workspace.projects.first?.targets.first else { throw .noTargets }
        return [first]
      case .named(let names):
        return try names.map { (name) throws(Error) in
          guard let target = all.first(where: { $0.name == name }) else {
            throw .noSuchTarget(name, available: all.map(\.name))
          }
          return target
        }
      case .scheme(let name):
        guard let scheme = workspace.schemes.first(where: { $0.name == name }) else {
          // Like Xcode, every target has an implicit scheme of the same name.
          if let target = all.first(where: { $0.name == name }) { return [target] }
          throw .noSuchScheme(name, available: workspace.schemes.map(\.name))
        }
        return scheme.targets.compactMap { guid in all.first { $0.guid == guid } }
    }
  }

  public static func translate(
    _ container: URL,
    options: XcodeProjTranslator.Options = XcodeProjTranslator.Options()
  ) throws(Error) -> TranslatedWorkspace {
    do throws(TranslationError) {
      return try XcodeProjTranslator.translate(containerAt: container, options: options)
    } catch {
      throw .translation(error)
    }
  }

  /// Translates, builds and locates the products of the selected targets.
  public static func run(
    _ options: Options,
    log: @escaping @Sendable (String) -> Void
  ) async throws(Error) -> BuildResult {
    let translated = try translate(options.container, options: options.translation)
    return try await run(options, translated: translated, log: log)
  }

  /// Builds and locates the products of the selected targets of an already
  /// translated container.
  public static func run(
    _ options: Options,
    translated: TranslatedWorkspace,
    log: @escaping @Sendable (String) -> Void
  ) async throws(Error) -> BuildResult {
    let targets = try select(options.targets, in: translated)
    let diagnostics = translated.diagnostics(affecting: targets)
    for diagnostic in diagnostics where diagnostic.severity == .warning {
      log(diagnostic.description)
    }
    let errors = diagnostics.filter { $0.severity == .error }
    guard errors.isEmpty else {
      throw .unsupportedFeatures(errors)
    }

    let configuration =
      options.configuration ?? translated.projects.first?.defaultConfiguration ?? "Release"
    let toolchain = options.toolchain ?? Toolchain.detect()

    do throws(BuildSession.Error) {
      return try await BuildSession.with(toolchain: toolchain, log: log) { session throws(
        BuildSession.Error
      ) in
        let products = try await build(
          targets, of: translated, configuration: configuration, options: options,
          in: session, log: log
        )
        return BuildResult(
          configuration: configuration,
          products: products,
          diagnostics: diagnostics
        )
      }
    } catch {
      throw .build(error)
    }
  }

  /// Builds `targets` in `session` and locates their products.
  static func build(
    _ targets: [TranslatedWorkspace.TargetSummary],
    of translated: TranslatedWorkspace,
    configuration: String,
    options: Options,
    in session: BuildSession,
    log: @escaping @Sendable (String) -> Void
  ) async throws(BuildSession.Error) -> [BuiltProduct] {
    let developerDirectory = try await session.developerDirectory()
    if options.verbose {
      log(
        "Using \(session.toolchain), with swift-build's developer directory at \(developerDirectory.path)"
      )
    }
    let tools = ToolLocator(
      sessionDeveloperDirectory: developerDirectory,
      toolchain: session.toolchain
    )
    let overrides = Self.overrides(options, tools: tools, log: log)
    if translated.compilesMetal(targets) && !tools.isAvailable("metal") {
      // Not a fallback: whether shipping .metal sources works depends on
      // the code (it must compile them at runtime), so only the caller knows.
      log(
        "warning: the Metal compiler isn't available (it ships with Xcode); if the code "
          + "compiles its shaders at runtime, use -metalSources copy "
          + "(XcodeProjTranslator.Options.metalSources)"
      )
    }

    let derivedData = options.derivedDataPath.standardizedFileURL
    let pif = derivedData.appendingPathComponent("swift-xcodebuild/workspace.pif")
    try await session.load(translated.workspace, writingTo: pif)
    let parameters = buildParameters(
      action: options.action, configuration: configuration, overrides: overrides,
      derivedData: derivedData, buildLocations: options.buildLocations
    )
    var request = buildRequest(parameters, targets: targets)
    request.schedulerLaneWidthOverride = options.jobs.map { UInt32(max($0, 1)) }
    let buildLog = BuildLog(verbose: options.verbose, log: log)
    try await session.build(request, log: buildLog)

    return try await locateProducts(of: targets, parameters: parameters) { setting, target throws(
      BuildSession.Error
    ) in
      try await session.evaluate(setting, target: target, parameters: parameters)
    }
  }

  /// The caller's overrides, plus the SDK, architectures and tool fallbacks.
  static func overrides(
    _ options: Options,
    tools: ToolLocator,
    log: (String) -> Void
  ) -> [String: String] {
    var overrides = options.overrides
    if let sdk = options.sdk { overrides["SDKROOT"] = sdk }
    if let variant = options.sdkVariant { overrides["SDK_VARIANT"] = variant }
    if !options.architectures.isEmpty {
      overrides["ARCHS"] = options.architectures.joined(separator: " ")
      overrides["ONLY_ACTIVE_ARCH"] = "NO"
    }
    let fallbacks = ToolFallback.overrides(adding: overrides, tools: tools)
    fallbacks.notes.forEach(log)
    return fallbacks.overrides
  }

  /// Where a selected target's product is, according to swift-build:
  /// `$(TARGET_BUILD_DIR)/$(FULL_PRODUCT_NAME)`, evaluated with the build's
  /// parameters. That accounts for the platform, configuration, action
  /// (`install` builds into `$(DSTROOT)$(INSTALL_PATH)`) and settings from
  /// `.xcconfig`s or overrides. Targets without a product on disk (aggregate
  /// and external targets, or a failed build) are left out.
  static func locateProducts(
    of targets: [TranslatedWorkspace.TargetSummary],
    parameters: SWBBuildParameters,
    evaluate: (_ setting: String, _ target: SwiftBuildPIF.PIF.GUID) async throws(BuildSession.Error) -> String
  ) async throws(BuildSession.Error) -> [BuiltProduct] {
    var products: [BuiltProduct] = []
    for target in targets where target.productType != nil {
      let directory = try await evaluate("TARGET_BUILD_DIR", target.guid)
      let name = try await evaluate("FULL_PRODUCT_NAME", target.guid)
      guard !directory.isEmpty, !name.isEmpty else { continue }
      let location = URL(fileURLWithPath: directory).appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: location.path) else { continue }
      products.append(
        BuiltProduct(target: target.name, productType: target.productType, location: location)
      )
    }
    return products
  }

  /// Copies products into `directory` (replacing existing copies), preserving
  /// symlinks so framework bundles stay intact.
  public static func copy(_ products: [BuiltProduct], to directory: URL) throws(Error) -> [URL] {
    let fileManager = FileManager.default
    do {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      throw .failedToCreateDirectory(directory, cause: error)
    }
    return try products.map { (product) throws(Error) in
      let destination = directory.appendingPathComponent(product.location.lastPathComponent)
      // Already in place (e.g. `directory` is the products directory).
      if destination.standardizedFileURL.resolvingSymlinksInPath().path
        == product.location.standardizedFileURL.resolvingSymlinksInPath().path
      {
        return destination
      }
      do {
        if fileManager.fileExists(atPath: destination.path)
          || (try? destination.checkResourceIsReachable()) == true
        {
          try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: product.location, to: destination)
      } catch {
        throw .failedToCopyProduct(product.location, destination: destination, cause: error)
      }
      return destination
    }
  }
}
