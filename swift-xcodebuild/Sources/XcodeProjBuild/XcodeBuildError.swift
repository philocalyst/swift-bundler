import Foundation

extension XcodeBuild {
  /// An error building an Xcode project or workspace.
  public enum Error: LocalizedError, CustomStringConvertible {
    case translation(TranslationError)
    case noSuchTarget(String, available: [String])
    case noSuchScheme(String, available: [String])
    case noTargets
    case unsupportedFeatures([Diagnostic])
    case build(BuildSession.Error)
    case failedToCreateDirectory(URL, cause: any Swift.Error)
    case failedToCopyProduct(URL, destination: URL, cause: any Swift.Error)

    public var description: String {
      switch self {
        case .translation(let error):
          return error.description
        case .noSuchTarget(let name, let available):
          return "No target named '\(name)'. Available targets: \(available.joined(separator: ", "))"
        case .noSuchScheme(let name, let available):
          let list =
            available.isEmpty
            ? "none (only shared schemes are visible)" : available.joined(separator: ", ")
          return "No scheme named '\(name)'. Available schemes: \(list)"
        case .noTargets:
          return "The project has no targets to build"
        case .unsupportedFeatures(let diagnostics):
          return "The requested targets use features that can't be built yet:\n"
            + diagnostics.map { "  \($0)" }.joined(separator: "\n")
        case .build(let error):
          return error.description
        case .failedToCreateDirectory(let directory, let cause):
          return "Failed to create '\(directory.path)': \(cause)"
        case .failedToCopyProduct(let product, let destination, let cause):
          return "Failed to copy '\(product.path)' to '\(destination.path)': \(cause)"
      }
    }

    public var errorDescription: String? { description }
  }
}
