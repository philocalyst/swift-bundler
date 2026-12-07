#if canImport(XcodeProj)
  import Foundation
  import SwiftBuildPIF
  import XcodeProj

  /// Translates one loaded project into a PIF project. Cross-project
  /// references resolve through `workspace`, which holds every loaded project.
  final class ProjectTranslator {
    let loaded: LoadedProject
    let projectsByPath: [String: LoadedProject]
    let options: XcodeProjTranslator.Options
    var diagnostics: [Diagnostic] = []

    /// GUIDs of every reference emitted into the group tree.
    var treeGUIDs: Set<PIF.GUID> = []
    /// Product file references, by UUID → the GUID of the producing target.
    let productTargets: [String: PIF.GUID]
    /// Expanded file-system-synchronized folders, by root group UUID.
    var synchronizedFolders: [String: [SynchronizedFile]] = [:]

    struct SynchronizedFile {
      var relativePath: String
      var guid: PIF.GUID
      var fileType: String
    }

    init(
      _ loaded: LoadedProject,
      projectsByPath: [String: LoadedProject],
      options: XcodeProjTranslator.Options
    ) {
      self.loaded = loaded
      self.projectsByPath = projectsByPath
      self.options = options
      var productTargets: [String: PIF.GUID] = [:]
      for target in loaded.project.targets {
        if let product = target.product {
          productTargets[product.uuid] = loaded.guid(target)
        }
      }
      self.productTargets = productTargets
    }

    func diagnose(_ severity: Diagnostic.Severity, _ message: String, target: PBXTarget? = nil) {
      diagnostics.append(Diagnostic(severity, message, target: target?.name))
    }

    // MARK: Project

    func translate() -> (PIF.Project, TranslatedWorkspace.ProjectSummary) {
      let project = loaded.project
      // The group tree goes first: targets refer to its GUIDs.
      let mainGroup = project.mainGroup!
      let groupTree = PIF.Group(
        guid: loaded.guid(mainGroup),
        name: mainGroup.name ?? loaded.url.deletingPathExtension().lastPathComponent,
        path: mainGroup.path ?? "",
        sourceTree: Self.sourceTree(mainGroup.sourceTree),
        children: mainGroup.children.compactMap {
          reference(
            for: $0,
            parentPath: loaded.resolve(mainGroup, parent: loaded.sourceRoot),
            inVariantGroup: false
          )
        }
      )

      let configurations = buildConfigurations(project.buildConfigurationList)
      let defaultConfiguration =
        project.buildConfigurationList?.defaultConfigurationName
        ?? configurations.last?.name ?? "Release"

      var targets: [PIF.Target] = []
      var summaries: [TranslatedWorkspace.TargetSummary] = []
      for target in project.targets {
        let (pifTarget, summary) = translate(target)
        targets.append(pifTarget)
        summaries.append(summary)
      }

      let pifProject = PIF.Project(
        guid: loaded.key,
        name: loaded.url.deletingPathExtension().lastPathComponent,
        path: PIF.literal(loaded.url.path),
        projectDirectory: PIF.literal(loaded.sourceRoot.path),
        developmentRegion: project.developmentRegion,
        knownRegions: project.knownRegions,
        defaultConfigurationName: defaultConfiguration,
        buildConfigurations: configurations,
        groupTree: groupTree,
        targets: targets
      )
      let summary = TranslatedWorkspace.ProjectSummary(
        name: pifProject.name,
        path: loaded.url,
        configurations: configurations.map(\.name),
        defaultConfiguration: defaultConfiguration,
        targets: summaries,
        schemes: []
      )
      return (pifProject, summary)
    }

    // MARK: Build configurations

    func buildConfigurations(_ list: XCConfigurationList?) -> [PIF.BuildConfiguration] {
      (list?.buildConfigurations ?? []).map { configuration in
        var baseReference: PIF.GUID?
        if let base = configuration.baseConfiguration {
          let guid = loaded.guid(base)
          if treeGUIDs.contains(guid) {
            baseReference = guid
          } else {
            diagnose(
              .warning,
              "Base configuration '\(base.path ?? base.uuid)' isn't in the project's file tree; ignoring it"
            )
          }
        }
        return PIF.BuildConfiguration(
          guid: loaded.guid(configuration),
          name: configuration.name,
          buildSettings: configuration.buildSettings.compactMapValues(Self.buildSetting),
          baseConfigurationFileReference: baseReference
        )
      }
    }

    /// pbxproj settings are strings or string arrays, but loose typing (and
    /// XcodeProj's parsing) can produce other scalars; PIF only allows strings.
    ///
    /// Xcode reads an array as its elements joined by spaces, each element
    /// shell-quoted as needed: `("\"$(SRCROOT)/A B\"", "-a -b")` is three
    /// words, `$(SRCROOT)/A B`, `-a` and `-b` (CMake's generator relies on
    /// this). A PIF array is a list of whole words, so join the elements and
    /// let swift-build split the result.
    static func buildSetting(_ value: Any) -> PIF.BuildSetting? {
      switch value {
        case let string as String: .string(string)
        case let strings as [String]: .string(strings.joined(separator: " "))
        case let values as [Any]: .string(values.map { "\($0)" }.joined(separator: " "))
        case let bool as Bool: .string(bool ? "YES" : "NO")
        case let number as NSNumber: .string(number.stringValue)
        default: nil
      }
    }
  }
#endif
