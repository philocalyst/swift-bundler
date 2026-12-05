import Foundation

/// Minimal synchronous process helpers. Commands without a `/` are resolved
/// through `PATH` via `env`.
public enum Subprocess {
  public struct Error: Swift.Error, CustomStringConvertible {
    public var command: [String]
    public var status: Int32
    public var output: String

    public var description: String {
      let rendered = command.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
      let tail = output.isEmpty ? "" : ":\n\(output)"
      return "`\(rendered)` exited with status \(status)\(tail)"
    }
  }

  static func process(_ command: String, _ arguments: [String], environment: [String: String]?, directory: URL?) -> Process {
    let process = Process()
    if command.contains("/") {
      process.executableURL = URL(fileURLWithPath: command)
      process.arguments = arguments
    } else {
      #if os(Windows)
        process.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\cmd.exe")
        process.arguments = ["/c", command] + arguments
      #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command] + arguments
      #endif
    }
    if let environment { process.environment = environment }
    if let directory { process.currentDirectoryURL = directory }
    return process
  }

  /// Runs a command, inheriting stdout/stderr, and throws on failure.
  public static func run(
    _ command: String,
    _ arguments: [String],
    environment: [String: String]? = nil,
    directory: URL? = nil
  ) throws(Error) {
    let process = process(command, arguments, environment: environment, directory: directory)
    process.standardInput = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      throw Error(command: [command] + arguments, status: -1, output: "\(error)")
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw Error(command: [command] + arguments, status: process.terminationStatus, output: "")
    }
  }

  /// Runs a command and returns its trimmed stdout. Stderr is captured into the
  /// error on failure.
  public static func output(
    _ command: String,
    _ arguments: [String],
    environment: [String: String]? = nil,
    directory: URL? = nil
  ) throws(Error) -> String {
    let process = process(command, arguments, environment: environment, directory: directory)
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    process.standardInput = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      throw Error(command: [command] + arguments, status: -1, output: "\(error)")
    }
    // Drain both pipes concurrently so neither can fill up and block the child.
    let errorData = Box()
    let group = DispatchGroup()
    DispatchQueue.global().async(group: group) {
      errorData.data = stderr.fileHandleForReading.readDataToEndOfFile()
    }
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    group.wait()

    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else {
      let message = String(decoding: errorData.data, as: UTF8.self)
      throw Error(command: [command] + arguments, status: process.terminationStatus, output: message)
    }
    return text
  }

  /// Written by one reader before `group.wait()` returns; never shared after.
  private final class Box: @unchecked Sendable {
    var data = Data()
  }
}
