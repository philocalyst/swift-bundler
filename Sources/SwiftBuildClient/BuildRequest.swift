import Foundation

/// A swift-build build request (`SWBBuildRequest`), as accepted by
/// `swbuild build --buildRequestFile`.
///
/// swift-build decodes requests with synthesized `Codable`, so every
/// non-optional property of `SWBBuildRequest` is a required key regardless of
/// its Swift default. ``json`` therefore always writes the full set.
public struct BuildRequest: Sendable, Hashable {
  public enum Action: String, Sendable, Hashable {
    case build, install, installhdrs, installapi, analyze, clean, docbuild
  }

  public var action: Action
  public var configuration: String
  public var targets: [PIF.GUID]
  /// The equivalent of `xcodebuild NAME=value` arguments.
  public var overrides: [String: String]
  /// Where products and intermediates go (`DerivedData`-style layout).
  public var derivedDataPath: URL
  public var continueBuildingAfterErrors: Bool

  public init(
    action: Action = .build,
    configuration: String,
    targets: [PIF.GUID],
    overrides: [String: String] = [:],
    derivedDataPath: URL,
    continueBuildingAfterErrors: Bool = false
  ) {
    self.action = action
    self.configuration = configuration
    self.targets = targets
    self.overrides = overrides
    self.derivedDataPath = derivedDataPath
    self.continueBuildingAfterErrors = continueBuildingAfterErrors
  }

  /// `<derivedData>/Build/Products`, matching xcodebuild's layout. Products of
  /// a configuration land in `<this>/<configuration><EFFECTIVE_PLATFORM_NAME>`.
  public var buildProductsPath: URL {
    derivedDataPath.appendingPathComponent("Build/Products")
  }

  public var buildIntermediatesPath: URL {
    derivedDataPath.appendingPathComponent("Build/Intermediates.noindex")
  }

  public var json: JSON {
    let derivedData = derivedDataPath.standardizedFileURL.path
    let arena: [String: JSON] = [
      "derivedDataPath": .string(derivedData),
      "buildProductsPath": .string(buildProductsPath.standardizedFileURL.path),
      "buildIntermediatesPath": .string(buildIntermediatesPath.standardizedFileURL.path),
      "pchPath": .string(derivedDataPath.appendingPathComponent("Build/Intermediates.noindex/PrecompiledHeaders").path),
      "indexPCHPath": .string(derivedDataPath.appendingPathComponent("Index.noindex/PrecompiledHeaders").path),
      "indexEnableDataStore": .bool(false),
    ]
    let parameters: JSON = [
      "action": .string(action.rawValue),
      "configurationName": .string(configuration),
      "arenaInfo": .object(arena),
      "overrides": [
        "commandLine": ["table": .object(overrides.mapValues(JSON.string))],
        "synthesized": ["table": [:]],
      ],
    ]
    return [
      "parameters": parameters,
      "configuredTargets": .array(targets.map { ["guid": .string($0)] }),
      "useParallelTargets": .bool(true),
      // Xcode infers dependencies from linked products; explicit target
      // dependencies (which the translator emits) are honoured regardless.
      "useImplicitDependencies": .bool(true),
      "dependencyScope": "workspace",
      "useDryRun": .bool(false),
      "continueBuildingAfterErrors": .bool(continueBuildingAfterErrors),
      "hideShellScriptEnvironment": .bool(true),
      "showNonLoggedProgress": .bool(false),
      "buildCommand": ["command": "build", "style": "buildOnly", "skipDependencies": .bool(false)],
      "schemeCommand": "launch",
      "enableIndexBuildArena": .bool(false),
      "useLegacyBuildLocations": .bool(false),
    ]
  }
}
