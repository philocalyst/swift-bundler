import Foundation
import SwiftBuild

extension XcodeBuild {
  /// The build parameters for a build (and for evaluating its settings):
  /// xcodebuild's derived data layout, with `overrides` as command-line
  /// settings (the equivalent of `xcodebuild NAME=value`).
  static func buildParameters(
    action: Action,
    configuration: String,
    overrides: [String: String],
    derivedData: URL,
    buildLocations: BuildLocations = .derivedData
  ) -> SWBBuildParameters {
    let build = derivedData.appendingPathComponent("Build")
    let intermediates = build.appendingPathComponent("Intermediates.noindex")
    // swift-build sets SYMROOT, OBJROOT and SHARED_PRECOMPS_DIR from the
    // arena's paths, over the projects' own, unless they're empty.
    let arenaPath = { (url: URL) in buildLocations == .derivedData ? url.path : "" }
    var parameters = SWBBuildParameters()
    parameters.action = action.rawValue
    parameters.configurationName = configuration
    parameters.arenaInfo = SWBArenaInfo(
      derivedDataPath: derivedData.path,
      // Products of a configuration land in
      // `<this>/<configuration><EFFECTIVE_PLATFORM_NAME>`.
      buildProductsPath: arenaPath(build.appendingPathComponent("Products")),
      buildIntermediatesPath: arenaPath(intermediates),
      pchPath: arenaPath(intermediates.appendingPathComponent("PrecompiledHeaders")),
      indexRegularBuildProductsPath: nil,
      indexRegularBuildIntermediatesPath: nil,
      indexPCHPath: derivedData.appendingPathComponent("Index.noindex/PrecompiledHeaders").path,
      indexDataStoreFolderPath: nil,
      indexEnableDataStore: false
    )
    var commandLine = SWBSettingsTable()
    for (name, value) in overrides {
      commandLine.set(value: value, for: name)
    }
    parameters.overrides.commandLine = commandLine
    return parameters
  }

  static func buildRequest(
    _ parameters: SWBBuildParameters,
    targets: [TranslatedWorkspace.TargetSummary]
  ) -> SWBBuildRequest {
    var request = SWBBuildRequest()
    request.parameters = parameters
    request.configuredTargets = targets.map { SWBConfiguredTarget(guid: $0.guid) }
    request.useParallelTargets = true
    // Xcode infers dependencies from linked products; explicit target
    // dependencies (which the translator emits) are honoured regardless.
    request.useImplicitDependencies = true
    request.dependencyScope = .workspace
    request.hideShellScriptEnvironment = true
    request.showNonLoggedProgress = false
    request.buildCommand = .build(style: .buildOnly, skipDependencies: false)
    return request
  }
}
