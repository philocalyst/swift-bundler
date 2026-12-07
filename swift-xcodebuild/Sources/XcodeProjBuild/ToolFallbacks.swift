import Foundation

/// Build steps that Xcode projects take for granted but that need Xcode's own
/// tools, each with the build setting that avoids it.
///
/// With only the Command Line Tools, a swift.org toolchain or Nix, some tools
/// are missing (or, for Nix, `clang` is upstream LLVM's rather than Apple's),
/// so the affected optional steps are turned off with command-line overrides.
/// Those beat the project's own values on purpose, since the step can't work;
/// a setting the caller overrides explicitly is left alone.
struct ToolFallback: Sendable {
  var condition: Condition
  var setting: String
  var value: String
  var consequence: String

  enum Condition: Sendable {
    /// An Xcode-only tool can't be found.
    case missing(tool: String)
    /// `clang` isn't Apple clang. Upstream clang compiles a header built with
    /// `-fmodule-name` (which Xcode passes for framework targets) as a C++20
    /// module interface, so precompiling a prefix header fails with "missing
    /// 'export module' declaration".
    case nonAppleClang
  }

  static let all: [ToolFallback] = [
    ToolFallback(
      condition: .missing(tool: "modules-verifier"), setting: "ENABLE_MODULE_VERIFIER", value: "NO",
      consequence: "framework modules won't be verified"
    ),
    ToolFallback(
      condition: .missing(tool: "clang-stat-cache"), setting: "SDK_STAT_CACHE_ENABLE", value: "NO",
      consequence: "the SDK stat cache is disabled"
    ),
    // Text-based stubs (.tbd) of dylibs and frameworks, as swift-build's own
    // non-Apple platforms do without tapi.
    ToolFallback(
      condition: .missing(tool: "tapi"), setting: "GENERATE_TEXT_BASED_STUBS", value: "NO",
      consequence: "no .tbd stubs are generated"
    ),
    ToolFallback(
      condition: .missing(tool: "tapi"), setting: "GENERATE_INTERMEDIATE_TEXT_BASED_STUBS",
      value: "NO",
      consequence: "dependents don't link against intermediate .tbd stubs"
    ),
    ToolFallback(
      condition: .nonAppleClang, setting: "GCC_PRECOMPILE_PREFIX_HEADER", value: "NO",
      consequence: "prefix headers are included rather than precompiled"
    ),
  ]

  /// The overrides to add to `overrides` for the conditions that hold, with
  /// a note for each.
  static func overrides(
    adding overrides: [String: String],
    tools: ToolLocator
  ) -> (overrides: [String: String], notes: [String]) {
    Self.overrides(
      adding: overrides,
      isAvailable: tools.isAvailable,
      isAppleClang: tools.isAppleClang
    )
  }

  static func overrides(
    adding overrides: [String: String],
    isAvailable: (String) -> Bool,
    isAppleClang: () -> Bool
  ) -> (overrides: [String: String], notes: [String]) {
    var result = overrides
    var notes: [String] = []
    // Each probe happens at most once, and only if needed.
    var available: [String: Bool] = [:]
    var appleClang: Bool?
    for fallback in all where overrides[fallback.setting] == nil {
      let reason: String?
      switch fallback.condition {
        case .missing(let tool):
          if available[tool] == nil { available[tool] = isAvailable(tool) }
          reason = available[tool]! ? nil : "\(tool) not found (it ships with Xcode)"
        case .nonAppleClang:
          if appleClang == nil { appleClang = isAppleClang() }
          reason = appleClang! ? nil : "clang isn't Apple clang"
      }
      guard let reason else { continue }
      result[fallback.setting] = fallback.value
      notes.append(
        "note: \(reason); setting \(fallback.setting)=\(fallback.value), so \(fallback.consequence)"
      )
    }
    return (result, notes)
  }
}

/// Finds the tools swift-build will run, by looking at the file system only:
/// the developer directories first (as swift-build does), then `PATH`.
struct ToolLocator: Sendable {
  /// Developer directories or toolchains, searched in `usr/bin` and
  /// `Toolchains/XcodeDefault.xctoolchain/usr/bin`.
  var developerDirectories: [URL]
  var searchPath: [URL]

  init(developerDirectories: [URL], searchPath: [URL]) {
    self.developerDirectories = developerDirectories
    self.searchPath = searchPath
  }

  /// The session's developer directory (the toolchain, for standalone
  /// toolchains), then the Apple developer directory and `PATH`.
  init(
    sessionDeveloperDirectory: URL?,
    toolchain: Toolchain,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) {
    var directories = [sessionDeveloperDirectory, toolchain.appleDeveloperDirectory].compactMap { $0 }
    if case .standalone(let root) = toolchain.kind { directories.insert(root, at: 0) }
    var seen: Set<String> = []
    self.init(
      developerDirectories: directories.filter { seen.insert($0.standardizedFileURL.path).inserted },
      searchPath: Toolchain.searchPath(environment)
    )
  }

  func locate(_ tool: String) -> URL? {
    Toolchain.find(tool, in: developerDirectories.flatMap(Toolchain.toolDirectories) + searchPath)
  }

  /// Whether swift-build will find `tool`.
  func isAvailable(_ tool: String) -> Bool {
    locate(tool) != nil
  }

  /// Whether the `clang` swift-build will use is Apple's, judged by where it
  /// is (see ``Toolchain/isAppleTool(_:)``) rather than by running it. Assumes
  /// so when there's no clang to judge, which keeps Xcode's behaviour.
  func isAppleClang() -> Bool {
    guard let clang = locate("clang") else { return true }
    return Toolchain.isAppleTool(clang.resolvingSymlinksInPath())
  }
}
