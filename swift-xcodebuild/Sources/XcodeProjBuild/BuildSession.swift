import Foundation
import SWBBuildService
import SwiftBuild
import SwiftBuildPIF

/// A swift-build build service running in this process, with one session, as
/// SwiftPM drives it (see `SwiftBuildSystem.swift` in SwiftPM).
public struct BuildSession {
  let service: SWBBuildService
  let session: SWBBuildServiceSession
  let toolchain: Toolchain

  /// Starts a service and a session for `toolchain`, runs `body`, and closes
  /// both again, whether or not `body` succeeds.
  static func with<Result>(
    toolchain: Toolchain,
    log: @Sendable (String) -> Void,
    _ body: (BuildSession) async throws(Error) -> Result
  ) async throws(Error) -> Result {
    let service: SWBBuildService
    do {
      service = try await SWBBuildService(
        connectionMode: .inProcessStatic(swiftbuildServiceEntryPoint)
      )
    } catch {
      throw .failedToStartService(cause: error)
    }

    var outcome: Swift.Result<Result, Error>
    do throws(Error) {
      let session = try await createSession(service: service, toolchain: toolchain, log: log)
      do throws(Error) {
        outcome = .success(
          try await body(BuildSession(service: service, session: session, toolchain: toolchain))
        )
      } catch {
        outcome = .failure(error)
      }
      do {
        try await session.close()
      } catch {
        // The first error explains more than a failure to clean up after it.
        if case .success = outcome { outcome = .failure(.failedToCloseSession(cause: error)) }
      }
    } catch {
      outcome = .failure(error)
    }
    await service.close()
    return try outcome.get()
  }

  /// Like SwiftPM: a toolchain from Xcode or the Command Line Tools is left to
  /// swift-build to register (as Xcode's own builds do); anything else is
  /// treated as a standalone toolchain.
  private static func createSession(
    service: SWBBuildService,
    toolchain: Toolchain,
    log: @Sendable (String) -> Void
  ) async throws(Error) -> SWBBuildServiceSession {
    let name = "swift-xcodebuild"
    let result: (
      Swift.Result<SWBBuildServiceSession, any Swift.Error>,
      [SwiftBuildMessage.DiagnosticInfo]
    )
    switch toolchain.kind {
      case .appleDeveloperDirectory:
        result = await service.createSession(
          name: name, developerPath: nil, resourceSearchPaths: [], cachePath: nil,
          inferiorProductsPath: nil, environment: nil
        )
      case .standalone(let root):
        result = await service.createSession(
          name: name, swiftToolchainPath: root.path, resourceSearchPaths: [], cachePath: nil,
          inferiorProductsPath: nil, environment: nil
        )
    }

    let (session, diagnostics) = result
    let messages = diagnostics.map { "\($0.kind.rawValue): \($0.message)" }
    switch session {
      case .success(let session):
        messages.forEach(log)
        return session
      case .failure(let error):
        throw .failedToCreateSession(cause: error, diagnostics: messages)
    }
  }

  /// The developer directory swift-build settled on (the toolchain, for a
  /// standalone toolchain).
  func developerDirectory() async throws(Error) -> URL {
    do {
      return URL(fileURLWithPath: try await session.developerPath())
    } catch {
      throw .failedToQueryDeveloperDirectory(cause: error)
    }
  }

  /// Writes `workspace` to `file` and loads it, as SwiftPM loads its PIF.
  func load(_ workspace: SwiftBuildPIF.PIF.Workspace, writingTo file: URL) async throws(Error) {
    let data: Data
    do throws(SwiftBuildPIF.PIF.EncodingError) {
      data = try workspace.encodedPIF()
    } catch {
      throw .failedToEncodePIF(cause: error)
    }
    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try data.write(to: file, options: .atomic)
    } catch {
      throw .failedToWritePIF(file, cause: error)
    }

    do {
      try await session.loadWorkspace(containerPath: file.path)
    } catch {
      throw .failedToLoadWorkspace(file, cause: error)
    }
    do {
      try await session.setSystemInfo(.default())
      // Passes this process's environment to the build, as swift-build's own CLI does:
      // build settings can come from the environment, as with xcodebuild.
      try await session.setUserInfo(.default)
    } catch {
      throw .failedToConfigureSession(cause: error)
    }
  }

  /// Runs `request`, handing every event to `log`.
  func build(_ request: SWBBuildRequest, log: BuildLog) async throws(Error) {
    let operation: SWBBuildOperation
    do {
      operation = try await session.createBuildOperation(
        request: request,
        delegate: PlanningDelegate()
      )
      for try await event in try await operation.start() {
        log.handle(event)
      }
    } catch {
      throw .failedToRunBuild(cause: error)
    }
    await operation.waitForCompletion()

    switch operation.state {
      case .succeeded:
        return
      case .failed:
        throw .buildFailed(errors: log.errors)
      case .cancelled, .aborted:
        throw .buildCancelled
      case .requested, .running:
        throw .unexpectedBuildState("\(operation.state)")
    }
  }

  /// Evaluates the build setting `name` for `target`, with the same
  /// parameters (configuration, action, overrides) as a build.
  func evaluate(
    _ name: String,
    target: SwiftBuildPIF.PIF.GUID,
    parameters: SWBBuildParameters
  ) async throws(Error) -> String {
    do {
      return try await session.evaluateMacroAsString(
        name, level: .target(target), buildParameters: parameters, overrides: nil
      )
    } catch {
      throw .failedToEvaluateSetting(name, target: target, cause: error)
    }
  }
}

/// Answers swift-build's questions during planning: ad-hoc signing gets the
/// entitlements it would get from Xcode; real identities aren't supported
/// (callers turn signing off, or sign afterwards).
private final class PlanningDelegate: SWBPlanningOperationDelegate, Sendable {
  func provisioningTaskInputs(
    targetGUID: String,
    provisioningSourceData: SWBProvisioningTaskInputsSourceData
  ) async -> SWBProvisioningTaskInputs {
    let identity = provisioningSourceData.signingCertificateIdentifier
    if identity.isEmpty {
      return SWBProvisioningTaskInputs()
    }
    guard identity == "-" else {
      let message = "unable to supply provisioning inputs for CODE_SIGN_IDENTITY=\(identity)"
      return SWBProvisioningTaskInputs(identityHash: "-", errors: [["description": message]])
    }

    let entitlements = provisioningSourceData.productTypeEntitlements
      .merging(provisioningSourceData.projectEntitlements ?? [:]) { _, new in new }
    var signed = provisioningSourceData.entitlementsDestination == "Signature" ? entitlements : [:]
    // Only simulators get an application identifier without a provisioning
    // profile, as with Xcode's "Sign to Run Locally". (swift-build's own CLI
    // signs it in, and macOS kills ad-hoc signed code that claims one.)
    let simulated =
      provisioningSourceData.entitlementsDestination == "__entitlements"
      ? entitlements.merging([
        "application-identifier": .plString(provisioningSourceData.bundleIdentifier)
      ]) { _, new in new }
      : [:]
    if provisioningSourceData.sdkRoot.contains("simulator") {
      signed["get-task-allow"] = .plBool(true)
    }
    return SWBProvisioningTaskInputs(
      identityHash: "-", identityName: "-", profileName: nil, profileUUID: nil, profilePath: nil,
      designatedRequirements: nil, signedEntitlements: signed, simulatedEntitlements: simulated,
      appIdentifierPrefix: nil, teamIdentifierPrefix: nil, isEnterpriseTeam: nil, keychainPath: nil,
      errors: [], warnings: []
    )
  }

  func executeExternalTool(
    commandLine: [String],
    workingDirectory: String?,
    environment: [String: String]
  ) async throws -> SWBExternalToolResult {
    // Let swift-build run tools itself.
    .deferred
  }
}
