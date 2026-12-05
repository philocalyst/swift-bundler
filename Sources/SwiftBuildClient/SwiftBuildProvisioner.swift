import Foundation

/// Builds swift-build from source when no installation is available.
///
/// The revision defaults to the swift-build release tag matching the active
/// Swift toolchain (e.g. `swift-6.3.3-RELEASE` for Swift 6.3.3), which is
/// guaranteed to compile with that toolchain and to agree with its specs.
/// Each revision is built once into a per-user cache directory.
public struct SwiftBuildProvisioner: Sendable {
  public static let repository = URL(string: "https://github.com/swiftlang/swift-build.git")!

  /// Swift Build only builds with (and has release tags from) Swift 6.2.
  public static let minimumSwiftVersion = (major: 6, minor: 2)

  /// The git revision (usually a release tag) to build.
  public var tag: String
  /// Where checkouts and builds are cached.
  public var cacheDirectory: URL
  /// The `swift` driver used to build swift-build.
  public var swift: String

  public init(tag: String, cacheDirectory: URL = Self.defaultCacheDirectory, swift: String = "swift") {
    self.tag = tag
    self.cacheDirectory = cacheDirectory
    self.swift = swift
  }

  public enum Error: Swift.Error, CustomStringConvertible {
    case unknownToolchainVersion(String)
    case toolchainTooOld(String)
    case commandFailed(String, Subprocess.Error)

    public var description: String {
      switch self {
        case .unknownToolchainVersion(let output):
          "Couldn't determine the Swift toolchain's version from:\n\(output)"
        case .toolchainTooOld(let version):
          """
          Building swift-build requires Swift \(minimumSwiftVersion.major).\(minimumSwiftVersion.minor) \
          or newer, but the active toolchain is Swift \(version). Install a newer toolchain, or \
          point $\(SwiftBuildInstallation.environmentVariable) at an existing swbuild (e.g. from \
          the Nix package `swiftPackages.swift-build`).
          """
        case .commandFailed(let what, let error):
          "Failed to \(what): \(error)"
      }
    }
  }

  /// A provisioner for the swift-build release matching the given (or active)
  /// toolchain, unless `revision` names one explicitly.
  public static func matchingToolchain(
    revision: String? = nil,
    swift: String = "swift",
    cacheDirectory: URL = defaultCacheDirectory
  ) throws(Error) -> SwiftBuildProvisioner {
    if let revision {
      return SwiftBuildProvisioner(tag: revision, cacheDirectory: cacheDirectory, swift: swift)
    }

    let output: String
    do {
      output = try Subprocess.output(swift, ["--version"])
    } catch {
      throw .commandFailed("query the Swift toolchain version", error)
    }
    guard let version = parseSwiftVersion(output) else {
      throw .unknownToolchainVersion(output)
    }
    let parts = version.split(separator: ".").compactMap { Int($0) }
    let (major, minor) = (parts.first ?? 0, parts.dropFirst().first ?? 0)
    guard (major, minor) >= minimumSwiftVersion else {
      throw .toolchainTooOld(version)
    }
    return SwiftBuildProvisioner(tag: "swift-\(version)-RELEASE", cacheDirectory: cacheDirectory, swift: swift)
  }

  /// Extracts e.g. `6.3.3` from `swift --version` output. A `.0` patch version
  /// is omitted by both the compiler and the tags (`swift-6.2-RELEASE`), so the
  /// version is used verbatim.
  static func parseSwiftVersion(_ output: String) -> String? {
    guard let range = output.range(of: #"Swift version (\d+\.\d+(\.\d+)?)"#, options: .regularExpression) else {
      return nil
    }
    return String(output[range].dropFirst("Swift version ".count))
  }

  public static var defaultCacheDirectory: URL {
    let environment = ProcessInfo.processInfo.environment
    let base: URL
    #if os(macOS)
      base = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches")
    #else
      if let xdg = environment["XDG_CACHE_HOME"], !xdg.isEmpty {
        base = URL(fileURLWithPath: xdg)
      } else {
        base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
      }
    #endif
    return base.appendingPathComponent("swift-bundler/swift-build")
  }

  var checkout: URL { cacheDirectory.appendingPathComponent(tag) }
  var scratch: URL { checkout.appendingPathComponent(".build") }
  var installedSwbuild: URL {
    scratch.appendingPathComponent("release").appendingPathComponent(SwiftBuildInstallation.executableName)
  }

  /// The provisioned installation, if it has already been built.
  public func existingInstallation() -> SwiftBuildInstallation? {
    FileManager.default.isExecutableFile(atPath: installedSwbuild.path)
      ? SwiftBuildInstallation(swbuild: installedSwbuild) : nil
  }

  /// Returns the cached installation, cloning and building it first if needed.
  public func provision(log: (String) -> Void) throws(Error) -> SwiftBuildInstallation {
    if let existing = existingInstallation() {
      return existing
    }

    if !FileManager.default.fileExists(atPath: checkout.appendingPathComponent("Package.swift").path) {
      log("Cloning swift-build \(tag) into \(checkout.path)")
      try? FileManager.default.removeItem(at: checkout)
      try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
      do {
        try Subprocess.run(
          "git",
          ["clone", "--quiet", "--depth", "1", "--branch", tag, Self.repository.absoluteString, checkout.path]
        )
      } catch {
        throw .commandFailed("clone swift-build \(tag)", error)
      }
    }

    // swbuild launches SWBBuildServiceBundle from its own directory, so both
    // products must be built.
    for product in ["SWBBuildServiceBundle", "swbuild"] {
      log("Building swift-build's \(product) (\(tag)); this happens once per toolchain version")
      do {
        try Subprocess.run(
          swift,
          ["build", "-c", "release", "--package-path", checkout.path, "--scratch-path", scratch.path, "--product", product]
        )
      } catch {
        throw .commandFailed("build swift-build's \(product)", error)
      }
    }

    // `--scratch-path` builds into `<scratch>/<triple>/release`, with a
    // `release` symlink beside it that `installedSwbuild` goes through.
    return SwiftBuildInstallation(swbuild: installedSwbuild)
  }
}
