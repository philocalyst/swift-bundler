import Foundation
import SwiftBuild

/// Turns swift-build's build events into concise log lines: target headers,
/// task descriptions, diagnostics, and the output of failed tasks. Collects
/// the errors that explain a failed build.
///
/// Events arrive one at a time from a single build operation, so there's no
/// concurrent access.
final class BuildLog: @unchecked Sendable {
  let verbose: Bool
  let log: @Sendable (String) -> Void
  private(set) var errors: [String] = []
  private(set) var result: SwiftBuildMessage.BuildCompletedInfo.Result?
  // By task ID. Output and diagnostics don't always carry their task's
  // signature, but they always carry its ID.
  private var taskOutput: [Int: Data] = [:]
  private var taskDescriptions: [Int: String] = [:]
  private var tasksWithErrors: Set<Int> = []
  /// `in target 'name' from project 'name'`, by target ID.
  private var targetContexts: [Int: String] = [:]

  init(verbose: Bool, log: @escaping @Sendable (String) -> Void) {
    self.verbose = verbose
    self.log = log
  }

  func handle(_ event: SwiftBuildMessage) {
    switch event {
      case .targetStarted(let info):
        targetContexts[info.targetID] =
          "in target '\(info.targetName)' from project '\(info.projectName)'"
        log("=== \(info.targetName) (\(info.projectName)) ===")
      case .taskStarted(let info):
        taskDescriptions[info.taskID] = info.executionDescription
        if verbose {
          logVerbosely(info)
        } else if !info.executionDescription.isEmpty {
          log(info.executionDescription)
        }
      case .output(let info):
        guard let task = Self.taskID(info), !verbose else {
          log(String(decoding: info.data, as: UTF8.self).trimmingCharacters(in: .newlines))
          return
        }
        taskOutput[task, default: Data()].append(info.data)
      case .taskComplete(let info):
        let output = taskOutput.removeValue(forKey: info.taskID)
        // `cancelled` tasks are collateral of another failure; don't blame them.
        guard info.result == .failed else { return }
        // Show the raw output unless structured errors already explained it.
        if !tasksWithErrors.contains(info.taskID), let output, !output.isEmpty {
          log(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines))
        }
        errors.append("\(taskDescriptions[info.taskID] ?? "A task") failed")
      case .diagnostic(let info):
        render(info)
      case .buildCompleted(let info):
        result = info.result
        log("** BUILD \(info.result == .ok ? "SUCCEEDED" : info.result.rawValue.uppercased()) **")
      // Legacy copies of `diagnostic` and `output` events, sent alongside them.
      case .taskDiagnostic, .targetDiagnostic, .buildDiagnostic, .taskOutput, .targetOutput,
        .buildOutput:
        break
      default:
        break
    }
  }

  /// A task as xcodebuild logs it: its rule info, then the indented working
  /// directory and command line. Tools that drive xcodebuild parse this
  /// (CMake finds the compiler and linker in it).
  private func logVerbosely(_ info: SwiftBuildMessage.TaskStartedInfo) {
    let context = info.targetID.flatMap { targetContexts[$0] }.map { " (\($0))" } ?? ""
    log("")
    log(info.ruleInfo + context)
    if let commandLine = info.commandLineDisplayString {
      log(commandLine.trimmingCharacters(in: .newlines))
    }
  }

  private func render(_ info: SwiftBuildMessage.DiagnosticInfo) {
    let location = Self.location(info.location).map { "\($0): " } ?? ""
    let line = "\(location)\(info.kind.rawValue): \(info.message)"
    log(line)
    if info.kind == .error {
      errors.append(line)
      if let task = Self.taskID(info) {
        tasksWithErrors.insert(task)
      }
    }
    info.childDiagnostics.forEach(render)
  }

  /// The task an event is about. `locationContext2`, which replaces the
  /// deprecated `locationContext`, only has the task's signature, and not
  /// always (SwiftPM falls back to `locationContext` too).
  private static func taskID(_ event: some TaskLocated) -> Int? {
    switch event.locationContext {
      case .task(let taskID, _), .globalTask(let taskID): taskID
      case .target, .global: nil
    }
  }

  /// `path:line:column` from a diagnostic's location.
  static func location(_ location: SwiftBuildMessage.DiagnosticInfo.Location) -> String? {
    switch location {
      case .path(let path, .textual(let line, let column)?):
        return "\(path):\(line)" + (column.map { ":\($0)" } ?? "")
      case .path(let path, _):
        return path
      case .buildSettings(let names):
        return names.joined(separator: ", ")
      case .buildFiles, .unknown:
        return nil
    }
  }
}

/// Reads `locationContext` without a deprecation warning for each use.
private protocol TaskLocated {
  var locationContext: SwiftBuildMessage.LocationContext { get }
}

extension SwiftBuildMessage.OutputInfo: TaskLocated {}
extension SwiftBuildMessage.DiagnosticInfo: TaskLocated {}
