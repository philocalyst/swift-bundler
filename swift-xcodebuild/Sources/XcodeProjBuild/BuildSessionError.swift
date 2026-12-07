import Foundation
import SwiftBuildPIF

extension BuildSession {
  /// An error from swift-build's build service.
  public enum Error: LocalizedError, CustomStringConvertible {
    case failedToStartService(cause: any Swift.Error)
    case failedToCreateSession(cause: any Swift.Error, diagnostics: [String])
    case failedToQueryDeveloperDirectory(cause: any Swift.Error)
    case failedToEncodePIF(cause: PIF.EncodingError)
    case failedToWritePIF(URL, cause: any Swift.Error)
    case failedToLoadWorkspace(URL, cause: any Swift.Error)
    case failedToConfigureSession(cause: any Swift.Error)
    case failedToRunBuild(cause: any Swift.Error)
    case buildFailed(errors: [String])
    case buildCancelled
    case unexpectedBuildState(String)
    case failedToEvaluateSetting(String, target: PIF.GUID, cause: any Swift.Error)
    case failedToCloseSession(cause: any Swift.Error)

    public var description: String {
      switch self {
        case .failedToStartService(let cause):
          return "Failed to start swift-build's build service: \(cause)"
        case .failedToCreateSession(let cause, let diagnostics):
          let details = diagnostics.map { "\n  \($0)" }.joined()
          return "Failed to create a swift-build session: \(cause)\(details)"
        case .failedToQueryDeveloperDirectory(let cause):
          return "Failed to get swift-build's developer directory: \(cause)"
        case .failedToEncodePIF(let cause):
          return cause.description
        case .failedToWritePIF(let file, let cause):
          return "Failed to write the PIF to '\(file.path)': \(cause)"
        case .failedToLoadWorkspace(let file, let cause):
          return "swift-build failed to load '\(file.path)': \(cause)"
        case .failedToConfigureSession(let cause):
          return "Failed to configure the swift-build session: \(cause)"
        case .failedToRunBuild(let cause):
          return "Failed to run the build: \(cause)"
        case .buildFailed(let errors):
          return errors.isEmpty
            ? "Build failed"
            : "Build failed:\n" + errors.map { "  \($0)" }.joined(separator: "\n")
        case .buildCancelled:
          return "The build was cancelled"
        case .unexpectedBuildState(let state):
          return "The build ended in an unexpected state (\(state))"
        case .failedToEvaluateSetting(let name, let target, let cause):
          return "Failed to evaluate \(name) for target \(target): \(cause)"
        case .failedToCloseSession(let cause):
          return "Failed to close the swift-build session: \(cause)"
      }
    }

    public var errorDescription: String? { description }
  }
}
