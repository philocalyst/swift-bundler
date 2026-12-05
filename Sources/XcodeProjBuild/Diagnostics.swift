import Foundation

/// Something the translation couldn't represent faithfully.
public struct Diagnostic: Sendable, Hashable, CustomStringConvertible {
  public enum Severity: String, Sendable, Hashable {
    /// The PIF differs from what Xcode would build, but probably harmlessly.
    case warning
    /// Building the affected target will fail or produce the wrong result.
    case error
  }

  public var severity: Severity
  public var message: String
  /// The target affected, if the problem is target-specific. Errors scoped to
  /// a target only fail builds that include that target.
  public var target: String?

  public init(_ severity: Severity, _ message: String, target: String? = nil) {
    self.severity = severity
    self.message = message
    self.target = target
  }

  public var description: String {
    let scope = target.map { " (target '\($0)')" } ?? ""
    return "\(severity.rawValue): \(message)\(scope)"
  }
}

/// Errors that stop translation outright.
public enum TranslationError: LocalizedError, CustomStringConvertible {
  case unsupportedContainer(URL)
  case failedToLoad(URL, any Error)
  case missingMainGroup(URL)
  case noProjects(URL)
  case unsupportedPlatform

  public var description: String {
    switch self {
      case .unsupportedContainer(let url):
        "'\(url.path)' is neither an .xcodeproj nor an .xcworkspace"
      case .failedToLoad(let url, let error):
        "Failed to load '\(url.path)': \(error)"
      case .missingMainGroup(let url):
        "'\(url.path)' has no main group"
      case .noProjects(let url):
        "'\(url.path)' doesn't reference any projects"
      case .unsupportedPlatform:
        "Reading Xcode projects isn't supported on this platform"
    }
  }

  public var errorDescription: String? { description }
}
