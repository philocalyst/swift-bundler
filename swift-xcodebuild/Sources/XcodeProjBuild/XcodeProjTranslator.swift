import Foundation
import SwiftBuildPIF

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
      let contents = try XcodeContainer.load(container)
      let loaded = contents.projects
      let byPath = Dictionary(
        loaded.map { ($0.url.path, $0) },
        uniquingKeysWith: { first, _ in first }
      )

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

      let schemes = SchemeResolver(projects: loaded, projectsByPath: byPath)
      for (index, project) in loaded.enumerated() {
        summaries[index].schemes = (project.xcodeproj.sharedData?.schemes ?? []).map {
          schemes.resolve(
            $0,
            relativeTo: project.url.deletingLastPathComponent(),
            preferring: project
          )
        }
      }
      // Workspaces have shared schemes of their own, beside the projects'.
      let workspaceSchemes = contents.workspace.map { workspace in
        Self.sharedSchemes(in: workspace).map {
          schemes.resolve($0, relativeTo: workspace.deletingLastPathComponent(), preferring: nil)
        }
      }

      let workspace = PIF.Workspace(
        guid: "W" + PIF.stableHash(contents.path).prefix(8),
        name: contents.name,
        path: contents.path,
        projects: projects
      )
      return TranslatedWorkspace(
        workspace: workspace,
        projects: summaries,
        workspaceSchemes: workspaceSchemes ?? [],
        diagnostics: diagnostics
      )
    #else
      throw .unsupportedPlatform
    #endif
  }
}

#if canImport(XcodeProj)
  extension XcodeProjTranslator {
    /// The shared schemes of a workspace, in
    /// `<name>.xcworkspace/xcshareddata/xcschemes`.
    static func sharedSchemes(in workspace: URL) -> [XCScheme] {
      let directory = workspace.appendingPathComponent("xcshareddata/xcschemes")
      let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
      return names.sorted().filter { $0.hasSuffix(".xcscheme") }.compactMap { name in
        try? XCScheme(pathString: directory.appendingPathComponent(name).path)
      }
    }
  }

  /// Maps the targets a scheme builds to GUIDs.
  struct SchemeResolver {
    let projectsByPath: [String: LoadedProject]
    /// Object IDs are only unique within a project, so this is the last
    /// resort, for references whose container can't be resolved.
    let anyProjectTargets: [String: PIF.GUID]

    init(projects: [LoadedProject], projectsByPath: [String: LoadedProject]) {
      self.projectsByPath = projectsByPath
      anyProjectTargets = Dictionary(
        projects.flatMap { project in project.project.targets.map { ($0.uuid, project.guid($0)) } },
        uniquingKeysWith: { first, _ in first }
      )
    }

    /// The targets `scheme` builds for running or archiving. Its buildable
    /// references name their project relative to `directory`
    /// (`container:Foo.xcodeproj`); failing that, `preferred` is checked
    /// before every other project.
    func resolve(
      _ scheme: XCScheme,
      relativeTo directory: URL,
      preferring preferred: LoadedProject?
    ) -> TranslatedWorkspace.Scheme {
      let entries = scheme.buildAction?.buildActionEntries ?? []
      let targets = entries
        .filter { $0.buildFor.contains(.running) || $0.buildFor.contains(.archiving) }
        .compactMap { entry in resolve(
          entry.buildableReference,
          relativeTo: directory,
          preferring: preferred
        ) }
      return TranslatedWorkspace.Scheme(name: scheme.name, targets: targets)
    }

    private func resolve(
      _ reference: XCScheme.BuildableReference,
      relativeTo directory: URL,
      preferring preferred: LoadedProject?
    ) -> PIF.GUID? {
      guard let identifier = reference.blueprintIdentifier else { return nil }
      var candidates: [LoadedProject] = []
      let container = reference.referencedContainer
      if container.hasPrefix("container:") {
        let path = String(container.dropFirst("container:".count))
        let url = URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL
        if let project = projectsByPath[url.path] { candidates.append(project) }
      }
      if let preferred { candidates.append(preferred) }
      for project in candidates where project.project.targets.contains(
        where: { $0.uuid == identifier }
      ) {
        return project.guid(identifier)
      }
      return anyProjectTargets[identifier]
    }
  }
#endif
