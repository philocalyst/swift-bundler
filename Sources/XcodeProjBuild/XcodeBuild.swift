import Foundation
import SwiftBuildClient

/// Builds targets of an Xcode project or workspace with swift-build: the
/// pipeline behind both `swift-xcodebuild` and the Swift Bundler builder.
public enum XcodeBuild {
  public enum TargetSelection: Sendable, Hashable {
    /// Xcode's default: the first target of the first project.
    case `default`
    case named([String])
    case scheme(String)
    case all
  }

  public struct Options: Sendable {
    public var container: URL
    public var targets: TargetSelection = .default
    /// Defaults to the project's default configuration.
    public var configuration: String?
    public var action: BuildRequest.Action = .build
    /// `SDKROOT`, e.g. `macosx`.
    public var sdk: String?
    /// Sets `ARCHS` (and disables `ONLY_ACTIVE_ARCH`).
    public var architectures: [String] = []
    /// The equivalent of `NAME=value` arguments to xcodebuild.
    public var overrides: [String: String] = [:]
    public var derivedDataPath: URL
    /// A `swbuild` to use instead of searching for one.
    public var swbuild: URL?
    /// Build swift-build from source if no installation is found.
    public var allowProvisioning = true
    /// swift-build revision to provision (defaults to the toolchain's release).
    public var swiftBuildRevision: String?
    public var verbose = false
    /// How the project is translated (e.g. Metal source handling).
    public var translation = XcodeProjTranslator.Options()

    public init(container: URL, derivedDataPath: URL) {
      self.container = container
      self.derivedDataPath = derivedDataPath
    }
  }

  public enum Error: LocalizedError, CustomStringConvertible {
    case translation(TranslationError)
    case noSuchTarget(String, available: [String])
    case noSuchScheme(String, available: [String])
    case noTargets
    case unsupportedFeatures([Diagnostic])
    case swiftBuildNotFound(provisioningError: (any Swift.Error)?)
    case provisioning(SwiftBuildProvisioner.Error)
    case io(any Swift.Error)
    case build(SwiftBuildRunner.BuildFailed)

    public var description: String {
      switch self {
        case .translation(let error):
          return error.description
        case .noSuchTarget(let name, let available):
          return "No target named '\(name)'. Available targets: \(available.joined(separator: ", "))"
        case .noSuchScheme(let name, let available):
          let list = available.isEmpty ? "none (only shared schemes are visible)" : available.joined(separator: ", ")
          return "No scheme named '\(name)'. Available schemes: \(list)"
        case .noTargets:
          return "The project has no targets to build"
        case .unsupportedFeatures(let diagnostics):
          return "The requested targets use features that can't be built yet:\n"
            + diagnostics.map { "  \($0)" }.joined(separator: "\n")
        case .swiftBuildNotFound(let provisioningError):
          let reason = provisioningError.map { "\n\($0)" } ?? ""
          return """
            Couldn't find swift-build's `swbuild`. Set $\(SwiftBuildInstallation.environmentVariable), \
            pass its path explicitly, or put it on PATH (Nix: swiftPackages.swift-build).\(reason)
            """
        case .provisioning(let error):
          return error.description
        case .io(let error):
          return "\(error)"
        case .build(let failure):
          return failure.description
      }
    }

    public var errorDescription: String? { description }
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
        let schemes = workspace.projects.flatMap(\.schemes)
        guard let scheme = schemes.first(where: { $0.name == name }) else {
          // Like Xcode, every target has an implicit scheme of the same name.
          if let target = all.first(where: { $0.name == name }) { return [target] }
          throw .noSuchScheme(name, available: schemes.map(\.name))
        }
        return scheme.targets.compactMap { guid in all.first { $0.guid == guid } }
    }
  }

  /// Finds swift-build, provisioning it from source when allowed.
  public static func installation(
    _ options: Options,
    log: (String) -> Void
  ) throws(Error) -> SwiftBuildInstallation {
    // A provisioner is needed to find a previously provisioned copy too, but
    // failing to make one (e.g. an old toolchain) only matters if nothing
    // else is found.
    var provisioner: SwiftBuildProvisioner?
    var provisionerError: SwiftBuildProvisioner.Error?
    do throws(SwiftBuildProvisioner.Error) {
      provisioner = try SwiftBuildProvisioner.matchingToolchain(revision: options.swiftBuildRevision)
    } catch {
      provisionerError = error
    }

    if let (installation, origin) = SwiftBuildInstallation.locate(explicit: options.swbuild, provisioner: provisioner) {
      if options.verbose { log("Using swbuild at \(installation.swbuild.path) (from \(origin))") }
      return installation
    }
    guard options.allowProvisioning, let provisioner else {
      throw .swiftBuildNotFound(provisioningError: options.allowProvisioning ? provisionerError : nil)
    }
    do throws(SwiftBuildProvisioner.Error) {
      return try provisioner.provision(log: log)
    } catch {
      throw .provisioning(error)
    }
  }

  public static func translate(
    _ container: URL,
    options: XcodeProjTranslator.Options = XcodeProjTranslator.Options()
  ) throws(Error) -> TranslatedWorkspace {
    do {
      return try XcodeProjTranslator.translate(containerAt: container, options: options)
    } catch {
      throw .translation(error)
    }
  }

  /// Translates, builds and locates the products of the selected targets.
  public static func run(
    _ options: Options,
    log: @escaping @Sendable (String) -> Void
  ) throws(Error) -> BuildResult {
    try run(options, translated: translate(options.container, options: options.translation), log: log)
  }

  /// Builds and locates the products of the selected targets of an already
  /// translated container.
  public static func run(
    _ options: Options,
    translated: TranslatedWorkspace,
    log: @escaping @Sendable (String) -> Void
  ) throws(Error) -> BuildResult {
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
    var overrides = options.overrides
    if let sdk = options.sdk { overrides["SDKROOT"] = sdk }
    if !options.architectures.isEmpty {
      overrides["ARCHS"] = options.architectures.joined(separator: " ")
      overrides["ONLY_ACTIVE_ARCH"] = "NO"
    }
    let fallbacks = ToolFallback.overrides(adding: overrides)
    overrides = fallbacks.overrides
    fallbacks.notes.forEach(log)
    if translated.compilesMetal(targets) && !ToolFallback.isAvailable("metal") {
      // Not a fallback: whether shipping .metal sources works depends on
      // the code (it must compile them at runtime), so only the caller knows.
      log(
        "warning: the Metal compiler isn't available (it ships with Xcode); if the code compiles "
          + "its shaders at runtime, use -metalSources copy (XcodeProjTranslator.Options.metalSources)"
      )
    }
    let derivedData = options.derivedDataPath.standardizedFileURL
    let request = BuildRequest(
      action: options.action,
      configuration: configuration,
      targets: targets.map(\.guid),
      overrides: overrides,
      derivedDataPath: derivedData
    )

    let installation = try installation(options, log: log)
    let runner = SwiftBuildRunner(installation: installation, verbose: options.verbose)
    do {
      try runner.build(translated.workspace, request: request, log: log)
    } catch let failure as SwiftBuildRunner.BuildFailed {
      throw .build(failure)
    } catch {
      throw .io(error)
    }

    let products = targets.compactMap { target -> BuiltProduct? in
      guard let name = target.productFileName,
        let location = locateProduct(named: name, configuration: configuration, in: request.buildProductsPath)
      else { return nil }
      return BuiltProduct(target: target.name, productType: target.productType, location: location)
    }
    return BuildResult(configuration: configuration, products: products, diagnostics: diagnostics)
  }

  /// Products land in `<products>/<configuration><EFFECTIVE_PLATFORM_NAME>`;
  /// the platform suffix depends on the SDK, so check every candidate.
  static func locateProduct(named name: String, configuration: String, in productsPath: URL) -> URL? {
    let candidates = (try? FileManager.default.contentsOfDirectory(atPath: productsPath.path)) ?? []
    let directories = candidates
      .filter { $0 == configuration || $0.hasPrefix(configuration + "-") }
      .sorted { $0.count < $1.count }
    return directories
      .map { productsPath.appendingPathComponent($0).appendingPathComponent(name) }
      .first { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// Copies products into `directory` (replacing existing copies), preserving
  /// symlinks so framework bundles stay intact.
  public static func copy(_ products: [BuiltProduct], to directory: URL) throws -> [URL] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return try products.map { product in
      let destination = directory.appendingPathComponent(product.location.lastPathComponent)
      // Already in place (e.g. `directory` is the products directory).
      if destination.standardizedFileURL.resolvingSymlinksInPath().path
        == product.location.standardizedFileURL.resolvingSymlinksInPath().path
      {
        return destination
      }
      if FileManager.default.fileExists(atPath: destination.path)
        || (try? destination.checkResourceIsReachable()) == true
      {
        try FileManager.default.removeItem(at: destination)
      }
      try FileManager.default.copyItem(at: product.location, to: destination)
      return destination
    }
  }
}
