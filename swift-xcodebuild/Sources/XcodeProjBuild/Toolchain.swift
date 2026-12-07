import Foundation

/// The Swift toolchain and developer directory the build uses, found on the
/// file system alone, without running any tools.
public struct Toolchain: Sendable, Hashable, CustomStringConvertible {
  public enum Kind: Sendable, Hashable {
    /// The toolchain of an Xcode or Command Line Tools installation. swift-build
    /// finds and registers it itself, as it does for Xcode.
    case appleDeveloperDirectory
    /// A standalone toolchain (swift.org, Nix, Linux), given as the directory
    /// containing its `bin` (or `usr/bin`).
    case standalone(URL)
  }

  public var kind: Kind
  /// The Apple developer directory (Xcode's or the Command Line Tools'), if
  /// any. Even with a standalone toolchain it provides SDKs and Xcode's tools.
  public var appleDeveloperDirectory: URL?

  public init(kind: Kind, appleDeveloperDirectory: URL?) {
    self.kind = kind
    self.appleDeveloperDirectory = appleDeveloperDirectory
  }

  public var description: String {
    switch kind {
      case .appleDeveloperDirectory:
        "the toolchain of \(appleDeveloperDirectory?.path ?? "the active developer directory")"
      case .standalone(let root):
        "the standalone toolchain at \(root.path)"
    }
  }

  /// The toolchain whose `swiftc` comes first on `PATH`, as SwiftPM does.
  ///
  /// Without a `swiftc` on `PATH`, swift-build is left to find one itself.
  public static func detect(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Toolchain {
    let developerDirectory = appleDeveloperDirectory(environment: environment)
    guard let swiftc = find("swiftc", in: searchPath(environment)) else {
      return Toolchain(kind: .appleDeveloperDirectory, appleDeveloperDirectory: developerDirectory)
    }
    let resolved = swiftc.resolvingSymlinksInPath()
    if isAppleTool(resolved) {
      return Toolchain(kind: .appleDeveloperDirectory, appleDeveloperDirectory: developerDirectory)
    }
    // `<toolchain>/usr/bin/swiftc` (swift.org, Linux) or `<prefix>/bin/swiftc` (Nix).
    var root = resolved.deletingLastPathComponent().deletingLastPathComponent()
    if root.lastPathComponent == "usr" {
      root.deleteLastPathComponent()
    }
    return Toolchain(kind: .standalone(root), appleDeveloperDirectory: developerDirectory)
  }

  /// The active Apple developer directory: `$DEVELOPER_DIR`, else what
  /// `xcode-select` points at (read from its symlink rather than by running
  /// it), else the Command Line Tools if they're installed.
  public static func appleDeveloperDirectory(environment: [String: String]) -> URL? {
    #if os(macOS)
      if let path = environment["DEVELOPER_DIR"], !path.isEmpty {
        return URL(fileURLWithPath: path)
      }
      let fileManager = FileManager.default
      if let selected = try? fileManager.destinationOfSymbolicLink(
        atPath: "/var/db/xcode_select_link"
      ) {
        return URL(fileURLWithPath: selected)
      }
      let candidates = [
        "/Applications/Xcode.app/Contents/Developer",
        commandLineToolsPath,
      ]
      return candidates.first(where: fileManager.fileExists(atPath:)).map(URL.init(fileURLWithPath:))
    #else
      return nil
    #endif
  }

  static let commandLineToolsPath = "/Library/Developer/CommandLineTools"

  /// Whether `tool` (with symlinks resolved) is one of Apple's: it's inside
  /// an Xcode or the Command Line Tools, or it's one of the `/usr/bin` shims
  /// that run the active developer directory's copy.
  ///
  /// Apple's toolchains don't come from anywhere else, and other toolchains
  /// (swift.org, Nix's LLVM) never install into those locations, so the
  /// location alone tells them apart without running the tool.
  static func isAppleTool(_ tool: URL) -> Bool {
    #if os(macOS)
      let path = tool.standardizedFileURL.path
      return path.hasPrefix(commandLineToolsPath + "/")
        || path.contains(".app/Contents/Developer/")
        || path.hasPrefix("/usr/bin/")
    #else
      return false
    #endif
  }

  /// The directories in `PATH`.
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

  /// The first executable named `name` in `directories`.
  static func find(_ name: String, in directories: [URL]) -> URL? {
    #if os(Windows)
      let fileName = name + ".exe"
    #else
      let fileName = name
    #endif
    return directories
      .map { $0.appendingPathComponent(fileName) }
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
  }

  /// Where tools from a developer directory or toolchain live, as swift-build
  /// searches them.
  static func toolDirectories(in developerDirectory: URL) -> [URL] {
    [
      developerDirectory.appendingPathComponent("usr/bin"),
      developerDirectory.appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/bin"),
    ]
  }
}
