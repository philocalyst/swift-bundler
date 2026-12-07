import Foundation
import SwiftBuildPIF

/// The result of translating an Xcode container: the PIF to hand to
/// swift-build, plus an index of what's in it for choosing targets and
/// locating their products.
public struct TranslatedWorkspace: Sendable {
  public var workspace: PIF.Workspace
  public var projects: [ProjectSummary]
  /// The workspace's own shared schemes (not its projects').
  public var workspaceSchemes: [Scheme]
  public var diagnostics: [Diagnostic]

  public struct ProjectSummary: Sendable, Hashable {
    public var name: String
    public var path: URL
    public var configurations: [String]
    public var defaultConfiguration: String
    public var targets: [TargetSummary]
    public var schemes: [Scheme]
  }

  public struct TargetSummary: Sendable, Hashable {
    public var guid: PIF.GUID
    public var name: String
    /// A product type identifier such as `com.apple.product-type.framework`;
    /// `nil` for aggregate and external targets.
    public var productType: String?
    /// The product's file name as the project records it, e.g.
    /// `Syphon.framework`. Only for matching products to targets before a
    /// build: settings from `.xcconfig`s or overrides can change the real
    /// name, so built products are located by asking swift-build.
    public var productFileName: String?
    /// GUIDs of targets this one depends on (explicitly or by linking/embedding
    /// their products).
    public var dependencies: [PIF.GUID]
  }

  public struct Scheme: Sendable, Hashable {
    public var name: String
    /// The targets the scheme builds for running, in order.
    public var targets: [PIF.GUID]
  }

  public var allTargets: [TargetSummary] {
    projects.flatMap(\.targets)
  }

  /// Every shared scheme: the workspace's first, then each project's.
  public var schemes: [Scheme] {
    workspaceSchemes + projects.flatMap(\.schemes)
  }

  /// Whether building `targets` (and their dependencies) compiles Metal
  /// shaders.
  public func compilesMetal(_ targets: [TargetSummary]) -> Bool {
    var metalFiles: Set<PIF.GUID> = []
    func collect(_ reference: PIF.Reference) {
      switch reference {
        case .file(let file):
          if file.fileType == "sourcecode.metal" { metalFiles.insert(file.guid) }
        case .group(let group), .variantGroup(let group), .versionGroup(let group):
          group.children.forEach(collect)
      }
    }
    workspace.projects.forEach { collect(.group($0.groupTree)) }
    guard !metalFiles.isEmpty else { return false }

    let selected = Set(closure(of: targets).map(\.guid))
    return workspace.projects.flatMap(\.targets).contains { target in
      selected.contains(target.guid)
        && target.buildPhases.flatMap(\.buildFiles).contains { file in
          if case .file(let guid) = file.reference { return metalFiles.contains(guid) }
          return false
        }
    }
  }

  /// The diagnostics that affect building `targets` (and their dependencies).
  public func diagnostics(affecting targets: [TargetSummary]) -> [Diagnostic] {
    let names = Set(closure(of: targets).map(\.name))
    return diagnostics.filter { $0.target.map(names.contains) ?? true }
  }

  /// `targets` plus everything they depend on, transitively.
  public func closure(of targets: [TargetSummary]) -> [TargetSummary] {
    let byGUID = Dictionary(
      allTargets.map { ($0.guid, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var seen: Set<PIF.GUID> = []
    var result: [TargetSummary] = []
    var queue = targets
    while let target = queue.popLast() {
      guard seen.insert(target.guid).inserted else { continue }
      result.append(target)
      queue.append(contentsOf: target.dependencies.compactMap { byGUID[$0] })
    }
    return result
  }
}
