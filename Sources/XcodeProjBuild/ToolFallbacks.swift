import Foundation
import SwiftBuildClient

/// Xcode-only tools that swift-build runs during ordinary builds, each with
/// the build setting that turns its step off.
///
/// Projects written for Xcode assume these tools exist. With only the Command
/// Line Tools, a swift.org toolchain or Nix they don't, so each missing tool
/// disables its (non-essential) step, unless the caller set that setting
/// explicitly.
struct ToolFallback: Sendable {
  var tool: String
  var setting: String
  var value: String
  var consequence: String

  static let all: [ToolFallback] = [
    ToolFallback(
      tool: "modules-verifier", setting: "ENABLE_MODULE_VERIFIER", value: "NO",
      consequence: "framework modules won't be verified"
    ),
    ToolFallback(
      tool: "clang-stat-cache", setting: "SDK_STAT_CACHE_ENABLE", value: "NO",
      consequence: "the SDK stat cache is disabled"
    ),
  ]

  /// The overrides to add to `overrides` for the tools `isAvailable` can't
  /// find, with a note for each.
  static func overrides(
    adding overrides: [String: String],
    isAvailable: (String) -> Bool = ToolFallback.isAvailable
  ) -> (overrides: [String: String], notes: [String]) {
    var result = overrides
    var notes: [String] = []
    for fallback in all where overrides[fallback.setting] == nil && !isAvailable(fallback.tool) {
      result[fallback.setting] = fallback.value
      notes.append(
        "note: \(fallback.tool) not found (it ships with Xcode); "
          + "setting \(fallback.setting)=\(fallback.value), so \(fallback.consequence)"
      )
    }
    return (result, notes)
  }

  /// Whether swift-build will find `tool`: on `PATH`, or in the active
  /// developer directory (which `xcrun` searches).
  static func isAvailable(_ tool: String) -> Bool {
    let environment = ProcessInfo.processInfo.environment
    for directory in SwiftBuildInstallation.searchPath(environment) {
      if FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent(tool).path) {
        return true
      }
    }
    #if os(macOS)
      if let found = try? Subprocess.output("/usr/bin/xcrun", ["--find", tool], environment: environment) {
        return !found.isEmpty
      }
    #endif
    return false
  }
}
