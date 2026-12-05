import Foundation

/// A usable swift-build installation: the `swbuild` command line driver (which
/// launches the `SWBBuildServiceBundle` service that sits beside it).
public struct SwiftBuildInstallation: Sendable, Hashable {
  /// The `swbuild` executable.
  public var swbuild: URL

  public init(swbuild: URL) {
    self.swbuild = swbuild
  }

  /// Where an installation came from; reported to users so that a surprising
  /// pick is easy to diagnose.
  public enum Origin: Sendable, Hashable, CustomStringConvertible {
    case explicit
    case environment(String)
    case besideExecutable
    case searchPath
    case toolchain
    case provisioned(tag: String)

    public var description: String {
      switch self {
        case .explicit: "--swbuild"
        case .environment(let name): "$\(name)"
        case .besideExecutable: "next to this executable"
        case .searchPath: "PATH"
        case .toolchain: "the active Swift toolchain"
        case .provisioned(let tag): "swift-build \(tag), built from source"
      }
    }
  }

  /// Environment variable naming a `swbuild` executable to use.
  public static let environmentVariable = "SWBUILD"

  /// Finds swift-build, in decreasing order of specificity:
  ///
  /// 1. `explicit` (a command line option)
  /// 2. `$SWBUILD`
  /// 3. next to the running executable (bundled distributions)
  /// 4. `PATH` (e.g. Nix's `swift-build` package)
  /// 5. the active Swift toolchain (`xcrun --find swbuild`, or beside `swift`)
  /// 6. a copy previously provisioned by ``SwiftBuildProvisioner``
  ///
  /// Returns `nil` when none of those has one; callers may then provision.
  public static func locate(
    explicit: URL? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    provisioner: SwiftBuildProvisioner? = nil
  ) -> (installation: SwiftBuildInstallation, origin: Origin)? {
    func usable(_ url: URL) -> SwiftBuildInstallation? {
      FileManager.default.isExecutableFile(atPath: url.path)
        ? SwiftBuildInstallation(swbuild: url) : nil
    }

    if let explicit {
      // An explicit choice is never silently replaced by another candidate.
      return (SwiftBuildInstallation(swbuild: explicit), .explicit)
    }

    if let path = environment[environmentVariable], !path.isEmpty {
      return (SwiftBuildInstallation(swbuild: URL(fileURLWithPath: path)), .environment(environmentVariable))
    }

    if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(),
      let found = usable(executable.deletingLastPathComponent().appendingPathComponent(executableName))
    {
      return (found, .besideExecutable)
    }

    if let found = searchPath(environment).lazy.compactMap({ usable($0.appendingPathComponent(executableName)) }).first {
      return (found, .searchPath)
    }

    if let found = toolchainCandidates(environment).lazy.compactMap(usable).first {
      return (found, .toolchain)
    }

    if let provisioner, let found = provisioner.existingInstallation() {
      return (found, .provisioned(tag: provisioner.tag))
    }

    return nil
  }

  static var executableName: String {
    #if os(Windows)
      "swbuild.exe"
    #else
      "swbuild"
    #endif
  }

  public static func searchPath(_ environment: [String: String]) -> [URL] {
    #if os(Windows)
      let separator: Character = ";"
    #else
      let separator: Character = ":"
    #endif
    return (environment["PATH"] ?? "")
      .split(separator: separator)
      .map { URL(fileURLWithPath: String($0)) }
  }

  /// Toolchains don't put `swbuild` on `PATH`, but recent ones ship it next to
  /// `swift`. Checked after `PATH` so that an explicitly installed copy wins.
  static func toolchainCandidates(_ environment: [String: String]) -> [URL] {
    var candidates: [URL] = []
    #if os(macOS)
      if let found = try? Subprocess.output("/usr/bin/xcrun", ["--find", "swbuild"], environment: environment),
        !found.isEmpty
      {
        candidates.append(URL(fileURLWithPath: found))
      }
    #endif
    for directory in searchPath(environment) {
      let swift = directory.appendingPathComponent("swift").resolvingSymlinksInPath()
      guard FileManager.default.fileExists(atPath: swift.path) else { continue }
      candidates.append(swift.deletingLastPathComponent().appendingPathComponent(executableName))
    }
    return candidates
  }
}
