import Foundation

/// Runs builds through `swbuild`, rendering its event stream as a build log.
public struct SwiftBuildRunner: Sendable {
  public var installation: SwiftBuildInstallation
  /// Print every task's command line and output, not just failures.
  public var verbose: Bool
  public var environment: [String: String]?

  public init(installation: SwiftBuildInstallation, verbose: Bool = false, environment: [String: String]? = nil) {
    self.installation = installation
    self.verbose = verbose
    self.environment = environment
  }

  public struct BuildFailed: Error, CustomStringConvertible {
    public var status: Int32
    public var errors: [String]

    public var description: String {
      errors.isEmpty
        ? "swbuild exited with status \(status)"
        : "Build failed:\n" + errors.map { "  \($0)" }.joined(separator: "\n")
    }
  }

  /// Writes `workspace` and `request` beside the derived data and builds.
  /// Log lines go to `log`; throws ``BuildFailed`` if the build fails.
  public func build(
    _ workspace: PIF.Workspace,
    request: BuildRequest,
    log: @escaping @Sendable (String) -> Void
  ) throws {
    let scratch = request.derivedDataPath.appendingPathComponent("swift-xcodebuild")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let pifFile = scratch.appendingPathComponent("workspace.pif")
    let requestFile = scratch.appendingPathComponent("request.json")
    try workspace.pifJSON().serialized().write(to: pifFile, atomically: true, encoding: .utf8)
    try request.json.serialized().write(to: requestFile, atomically: true, encoding: .utf8)

    let process = Process()
    process.executableURL = installation.swbuild
    process.arguments = ["build", pifFile.path, "--buildRequestFile", requestFile.path]
    process.currentDirectoryURL = scratch
    process.standardInput = FileHandle.nullDevice
    if let environment { process.environment = environment }
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.standardError

    let renderer = EventRenderer(verbose: verbose, log: log)
    try process.run()
    let handle = stdout.fileHandleForReading
    var decoder = FrameDecoder()
    while true {
      let chunk = handle.availableData
      if chunk.isEmpty { break }
      for item in decoder.push(chunk) {
        renderer.handle(item)
      }
    }
    for item in decoder.finish() {
      renderer.handle(item)
    }
    process.waitUntilExit()

    // swbuild exits 0 only for a successful build, but also exits 0 for an
    // unknown command, so require an explicit successful completion too.
    if process.terminationStatus != 0 || renderer.result != "ok" {
      // Legacy diagnostics carry no severity, so they only explain a failure
      // that nothing else did.
      var errors = renderer.errors.isEmpty ? renderer.unmatchedLegacyMessages : renderer.errors
      if errors.isEmpty, renderer.result == nil {
        errors.append("swbuild didn't report a build result")
      }
      throw BuildFailed(status: process.terminationStatus, errors: errors)
    }
  }
}

/// Splits `swbuild`'s stdout into events (`<byteCount>\n<json>\n`, the framing
/// swiftc uses for streamed JSON) and plain text lines (anything that isn't
/// framed, such as the final error message).
struct FrameDecoder {
  enum Item {
    case event([String: Any])
    case text(String)
  }

  private var buffer: [UInt8] = []

  mutating func push(_ data: Data) -> [Item] {
    buffer.append(contentsOf: data)
    var items: [Item] = []
    // Start of the unconsumed bytes; the buffer is compacted once per push.
    var offset = 0
    while let newline = buffer[offset...].firstIndex(of: UInt8(ascii: "\n")) {
      let line = String(decoding: buffer[offset..<newline], as: UTF8.self)
      if let count = Int(line), count >= 0 {
        let start = newline + 1
        // Wait for the rest of the frame.
        guard buffer.count - start >= count else { break }
        let payload = buffer[start..<(start + count)]
        // A bare number on its own line that isn't followed by JSON is text.
        if payload.first == UInt8(ascii: "{"),
          let object = try? JSONSerialization.jsonObject(with: Data(payload)) as? [String: Any]
        {
          items.append(.event(object))
          offset = start + count
          if offset < buffer.count, buffer[offset] == UInt8(ascii: "\n") {
            offset += 1
          }
          continue
        }
      }
      if !line.isEmpty { items.append(.text(line)) }
      offset = newline + 1
    }
    buffer.removeFirst(offset)
    return items
  }

  mutating func finish() -> [Item] {
    defer { buffer = [] }
    let text = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? [] : [.text(text)]
  }
}

/// Turns swift-build events into concise log lines: target headers, task
/// descriptions, diagnostics, and the output of failed tasks.
///
/// Keys follow swift-build's `SwiftBuildMessage` encoding. For `diagnostic`
/// messages swbuild encodes the diagnostic's severity under the same `kind`
/// key as the message discriminator, so the severity is what arrives.
final class EventRenderer: @unchecked Sendable {
  let verbose: Bool
  let log: @Sendable (String) -> Void
  private(set) var result: String?
  private(set) var errors: [String] = []
  private var taskOutput: [Int: String] = [:]
  private var taskDescriptions: [Int: String] = [:]
  private var tasksWithErrors: Set<Int> = []
  private var renderedMessages: Set<String> = []
  /// Legacy diagnostics with no structured counterpart (severity unknown).
  private(set) var unmatchedLegacyMessages: [String] = []

  static let severities: Set<String> = ["error", "warning", "note", "remark"]

  init(verbose: Bool, log: @escaping @Sendable (String) -> Void) {
    self.verbose = verbose
    self.log = log
  }

  func handle(_ item: FrameDecoder.Item) {
    switch item {
      case .text(let text):
        log(text)
        if text.hasPrefix("error:") {
          errors.append(String(text.dropFirst("error:".count)).trimmingCharacters(in: .whitespaces))
        }
      case .event(let event):
        handle(event)
    }
  }

  private func handle(_ event: [String: Any]) {
    let kind = event["kind"] as? String ?? ""
    if Self.severities.contains(kind) || kind == "diagnostic" {
      render(diagnostic: event)
      return
    }

    switch kind {
      case "targetStarted":
        if let name = event["name"] as? String {
          let project = (event["projectName"] as? String).map { " (\($0))" } ?? ""
          log("=== \(name)\(project) ===")
        }
      case "taskStarted":
        guard let id = event["id"] as? Int else { return }
        let description = event["executionDescription"] as? String ?? ""
        taskDescriptions[id] = description
        if !description.isEmpty { log(description) }
        if verbose, let commandLine = event["commandLineDisplayString"] as? String {
          log("    \(commandLine)")
        }
      case "taskOutput":
        // `TaskOutputInfo.data` is plain text (unlike `OutputInfo.data`).
        guard let id = event["taskID"] as? Int, let text = event["data"] as? String else { return }
        if verbose {
          log(text.trimmingCharacters(in: .newlines))
        } else {
          taskOutput[id, default: ""] += text
        }
      case "taskComplete":
        guard let id = event["id"] as? Int else { return }
        let output = taskOutput.removeValue(forKey: id)
        // `cancelled` tasks are collateral of another failure; don't blame them.
        let failed = event["result"] as? String == "failed"
        guard failed else { return }
        // Show the raw output unless structured errors already explained it.
        if !tasksWithErrors.contains(id), let output, !output.isEmpty {
          log(output.trimmingCharacters(in: .newlines))
        }
        errors.append("\(taskDescriptions[id] ?? "A task") failed")
      case "taskDiagnostic", "targetDiagnostic", "buildDiagnostic":
        // Legacy, unstructured copies (message only, no severity) of the
        // structured `diagnostic` events swbuild sends just before them.
        // Only show those that weren't already rendered.
        guard let message = event["message"] as? String, !renderedMessages.contains(message) else { return }
        log(message)
        unmatchedLegacyMessages.append(message)
      case "buildCompleted":
        result = event["result"] as? String
        log("** BUILD \(result == "ok" ? "SUCCEEDED" : (result ?? "FINISHED").uppercased()) **")
      default:
        break
    }
  }

  private func render(diagnostic info: [String: Any]) {
    guard let message = info["message"] as? String else { return }
    let kind = info["kind"] as? String ?? "note"
    let severity = Self.severities.contains(kind) ? kind : "note"
    let location = Self.location(info["location"]).map { "\($0): " } ?? ""
    let line = "\(location)\(severity): \(message)"
    log(line)
    renderedMessages.insert(message)
    if severity == "error" {
      errors.append(line)
      if let context = info["locationContext2"] as? [String: Any], let id = context["taskID"] as? Int {
        tasksWithErrors.insert(id)
      }
    }
    for child in info["childDiagnostics"] as? [[String: Any]] ?? [] {
      render(diagnostic: child)
    }
  }

  /// `path:line:column` from a diagnostic's location, which swift-build
  /// encodes flat: `{"locationType": "path", "path": …, "line": …}`.
  static func location(_ value: Any?) -> String? {
    guard let location = value as? [String: Any], let path = location["path"] as? String else {
      return nil
    }
    guard let line = location["line"] as? Int else { return path }
    let column = (location["column"] as? Int).map { ":\($0)" } ?? ""
    return "\(path):\(line)\(column)"
  }
}

