import Foundation
import SwiftBuildClient

#if canImport(XcodeProj)
  import XcodeProj
#endif

/// Translates Xcode projects and workspaces into swift-build's PIF.
public enum XcodeProjTranslator {
  public struct Options: Sendable, Hashable {
    /// How to treat Metal shader sources.
    public var metalSources: MetalSources = .compile

    public enum MetalSources: String, Sendable, Hashable, CaseIterable {
      /// Compile them into a `default.metallib`, as Xcode does. Needs the
      /// Metal toolchain, which ships with Xcode only.
      case compile
      /// Copy the sources into the product's resources instead, for code
      /// that compiles them at runtime (`newLibraryWithSource:`) when the
      /// Metal toolchain isn't available (Command Line Tools, Nix).
      case copy
    }

    /// Whether to keep DocC catalogs (`.docc`) in Compile Sources.
    ///
    /// Off by default: plain builds never use them, yet swift-build looks
    /// for `docc` (which only ships with Xcode) as soon as a target has
    /// one, failing with "docc is not absolute" elsewhere.
    public var includeDocumentationCatalogs = false

    public init(metalSources: MetalSources = .compile, includeDocumentationCatalogs: Bool = false) {
      self.metalSources = metalSources
      self.includeDocumentationCatalogs = includeDocumentationCatalogs
    }
  }

  /// Translates an `.xcodeproj` or `.xcworkspace` (and every project it
  /// references) into a single PIF workspace.
  public static func translate(
    containerAt container: URL,
    options: Options = Options()
  ) throws(TranslationError) -> TranslatedWorkspace {
    #if canImport(XcodeProj)
      let (name, path, loaded) = try XcodeContainer.load(container)
      let byPath = Dictionary(loaded.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })

      var projects: [PIF.Project] = []
      var summaries: [TranslatedWorkspace.ProjectSummary] = []
      var diagnostics: [Diagnostic] = []
      for project in loaded {
        let translator = ProjectTranslator(project, projectsByPath: byPath, options: options)
        let (pifProject, summary) = translator.translate()
        projects.append(pifProject)
        summaries.append(summary)
        diagnostics += translator.diagnostics
      }

      // Schemes may reference targets in any loaded project, but object IDs
      // are only unique within a project, so prefer the scheme's own.
      let anyProjectTargets = Dictionary(
        loaded.flatMap { project in project.project.targets.map { ($0.uuid, project.guid($0)) } },
        uniquingKeysWith: { first, _ in first }
      )
      for (index, project) in loaded.enumerated() {
        let ownTargets = Dictionary(
          project.project.targets.map { ($0.uuid, project.guid($0)) },
          uniquingKeysWith: { first, _ in first }
        )
        summaries[index].schemes = (project.xcodeproj.sharedData?.schemes ?? []).map { scheme in
          let entries = scheme.buildAction?.buildActionEntries ?? []
          let targets = entries
            .filter { $0.buildFor.contains(.running) || $0.buildFor.contains(.archiving) }
            .compactMap { $0.buildableReference.blueprintIdentifier.flatMap { ownTargets[$0] ?? anyProjectTargets[$0] } }
          return TranslatedWorkspace.Scheme(name: scheme.name, targets: targets)
        }
      }

      let workspace = PIF.Workspace(
        guid: "W" + JSON.string(path).contentHash.prefix(8),
        name: name,
        path: path,
        projects: projects
      )
      return TranslatedWorkspace(workspace: workspace, projects: summaries, diagnostics: diagnostics)
    #else
      throw .unsupportedPlatform
    #endif
  }
}
