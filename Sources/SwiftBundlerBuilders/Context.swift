import Foundation

/// Context provided to builders.
public protocol BuilderContext {
  /// The directory to output built products to. Unique to the library/app
  /// getting built so can be used for various other temporary files too.
  var buildDirectory: URL { get }

  /// The names of the project's products that Swift Bundler needs, as
  /// declared under `[projects.<name>.products]`. Empty if the invoking
  /// Swift Bundler predates this property, in which case builders should
  /// build everything.
  var requestedProducts: [String] { get }

  /// The build configuration Swift Bundler is building with (`debug` or
  /// `release`), if known.
  var configuration: String? { get }

  /// The platform being built for, as named by Swift Bundler (e.g. `macOS`,
  /// `iOSSimulator`, `linux`), if known.
  var platform: String? { get }

  /// The architectures being built for (e.g. `arm64`, `x86_64`), if known.
  var architectures: [String] { get }

  /// Runs the given command (either a path or a tool name) with the given
  /// arguments.
  func run(_ command: String, _ arguments: [String]) async throws
}

extension BuilderContext {
  public var requestedProducts: [String] { [] }
  public var configuration: String? { nil }
  public var platform: String? { nil }
  public var architectures: [String] { [] }
}
