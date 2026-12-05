import Foundation
import SwiftBuildClient

/// The result of translating an Xcode container: the PIF to hand to
/// swift-build, plus an index of what's in it for choosing targets and
/// locating their products.
public struct TranslatedWorkspace: Sendable {
  public var workspace: PIF.Workspace
  public var projects: [ProjectSummary]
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
    /// The product's file name in the products directory, e.g. `Syphon.framework`.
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

  /// Whether swift-build will be asked to compile Metal shaders.
  public var containsMetalSources: Bool {
    func contains(_ reference: PIF.Reference) -> Bool {
      switch reference {
        case .file(let file): file.fileType == "sourcecode.metal"
        case .group(let group), .variantGroup(let group), .versionGroup(let group):
          group.children.contains(where: contains)
      }
    }
    return workspace.projects.contains { contains(.group($0.groupTree)) }
  }

  /// The diagnostics that affect building `targets` (and their dependencies).
  public func diagnostics(affecting targets: [TargetSummary]) -> [Diagnostic] {
    let names = Set(closure(of: targets).map(\.name))
    return diagnostics.filter { $0.target.map(names.contains) ?? true }
  }

  /// `targets` plus everything they depend on, transitively.
  public func closure(of targets: [TargetSummary]) -> [TargetSummary] {
    let byGUID = Dictionary(allTargets.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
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
