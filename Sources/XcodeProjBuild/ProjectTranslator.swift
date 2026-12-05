#if canImport(XcodeProj)
  import Foundation
  import SwiftBuildClient
  import XcodeProj

  /// Translates one loaded project into a PIF project. Cross-project
  /// references resolve through `workspace`, which holds every loaded project.
  final class ProjectTranslator {
    let loaded: LoadedProject
    let projectsByPath: [String: LoadedProject]
    let options: XcodeProjTranslator.Options
    private(set) var diagnostics: [Diagnostic] = []

    /// GUIDs of every reference emitted into the group tree.
    private var treeGUIDs: Set<PIF.GUID> = []
    /// Product file references, by UUID → the GUID of the producing target.
    private let productTargets: [String: PIF.GUID]
    /// Expanded file-system-synchronized folders, by root group UUID.
    private var synchronizedFolders: [String: [SynchronizedFile]] = [:]

    struct SynchronizedFile {
      var relativePath: String
      var guid: PIF.GUID
      var fileType: String
    }

    init(_ loaded: LoadedProject, projectsByPath: [String: LoadedProject], options: XcodeProjTranslator.Options) {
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

    private func diagnose(_ severity: Diagnostic.Severity, _ message: String, target: PBXTarget? = nil) {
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
          reference(for: $0, parentPath: loaded.resolve(mainGroup, parent: loaded.sourceRoot), inVariantGroup: false)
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

    // MARK: Group tree

    static func sourceTree(_ tree: PBXSourceTree?) -> PIF.SourceTree {
      switch tree {
        case .group?, .none?, nil: .group
        case .absolute?: .absolute
        case .sourceRoot?: .sourceRoot
        case .buildProductsDir?: .builtProductsDir
        case .sdkRoot?: PIF.SourceTree(rawValue: "SDKROOT")
        case .developerDir?: PIF.SourceTree(rawValue: "DEVELOPER_DIR")
        case .custom(let setting)?: PIF.SourceTree(rawValue: setting)
      }
    }

    private func reference(for element: PBXFileElement, parentPath: URL?, inVariantGroup: Bool) -> PIF.Reference? {
      // Products (and proxies for other projects' products) aren't part of
      // the PIF group tree; build files refer to their targets instead.
      if productTargets[element.uuid] != nil || element is PBXReferenceProxy {
        return nil
      }

      let guid = loaded.guid(element)
      let path = loaded.resolve(element, parent: parentPath)
      treeGUIDs.insert(guid)

      switch element {
        case let root as PBXFileSystemSynchronizedRootGroup:
          return .group(synchronizedGroup(root, at: path))

        case let group as PBXGroup:
          let children = group.children.compactMap {
            reference(for: $0, parentPath: path, inVariantGroup: group is PBXVariantGroup)
          }
          let pifGroup = PIF.Group(
            guid: guid,
            // The loader requires a non-empty name, which Xcode doesn't.
            name: group.name ?? group.path ?? "Group",
            path: group.path ?? "",
            sourceTree: Self.sourceTree(group.sourceTree),
            children: children
          )
          switch group {
            case is PBXVariantGroup: return .variantGroup(pifGroup)
            case is XCVersionGroup: return .versionGroup(pifGroup)
            default: return .group(pifGroup)
          }

        case let file as PBXFileReference:
          let filePath = file.path ?? file.name ?? ""
          return .file(
            PIF.FileReference(
              guid: guid,
              name: file.name,
              path: filePath,
              sourceTree: Self.sourceTree(file.sourceTree),
              fileType: pifFileType(Self.xcodeFileType(of: file)),
              // Children of a variant group are its localisations; their
              // names are the region (`en`, `Base`).
              regionVariantName: inVariantGroup ? file.name : nil
            ))

        default:
          diagnose(.warning, "Skipping unsupported file element \(type(of: element)) '\(element.path ?? element.uuid)'")
          return nil
      }
    }

    /// A file reference's Xcode file type, as Xcode resolves it: an explicit
    /// type beats the last known one, and the extension is the fallback.
    static func xcodeFileType(of file: PBXFileReference) -> String {
      file.explicitFileType ?? file.lastKnownFileType
        ?? FileTypes.identifier(forPath: file.path ?? file.name ?? "")
    }

    /// The file type swift-build sees for a reference of Xcode type `type`.
    ///
    /// swift-build picks build rules by file type in every phase, Copy Bundle
    /// Resources included, so a `.metal` file moved there would still be
    /// compiled; as plain text it's copied as is.
    private func pifFileType(_ type: String) -> String {
      if options.metalSources == .copy && type == "sourcecode.metal" { return "text" }
      return type
    }

    /// Expands an Xcode 16 synchronised folder into an ordinary group by
    /// reading the directory; targets' build files are synthesised later.
    private func synchronizedGroup(_ root: PBXFileSystemSynchronizedRootGroup, at location: URL?) -> PIF.Group {
      var files: [SynchronizedFile] = []
      let explicitFolders = Set(root.explicitFolders ?? [])
      let explicitTypes = root.explicitFileTypes ?? [:]

      func expand(_ directory: URL, relativePath: String) -> [PIF.Reference] {
        let fileManager = FileManager.default
        guard
          let names = try? fileManager.contentsOfDirectory(atPath: directory.path)
        else { return [] }

        return names.sorted().compactMap { name -> PIF.Reference? in
          guard !name.hasPrefix(".") else { return nil }
          let url = directory.appendingPathComponent(name)
          let relative = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
          let guid = loaded.guid("\(root.uuid)/\(relative)")
          treeGUIDs.insert(guid)

          var isDirectory: ObjCBool = false
          fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
          // Symlinked directories are taken as opaque, which also rules out
          // following a link back up the tree forever.
          let isSymlink =
            (try? fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
          if isDirectory.boolValue && !isSymlink && !explicitFolders.contains(relative)
            && !FileTypes.isOpaqueDirectory(name)
          {
            let children = expand(url, relativePath: relative)
            return .group(PIF.Group(guid: guid, name: name, path: PIF.literal(name), children: children))
          }

          let fileType =
            explicitTypes[relative]
            ?? FileTypes.identifier(forPath: name, isDirectory: isDirectory.boolValue)
          files.append(SynchronizedFile(relativePath: relative, guid: guid, fileType: fileType))
          return .file(PIF.FileReference(guid: guid, path: PIF.literal(name), fileType: pifFileType(fileType)))
        }
      }

      let children: [PIF.Reference]
      if let location {
        children = expand(location, relativePath: "")
      } else {
        diagnose(.warning, "Can't locate synchronized folder '\(root.path ?? root.uuid)'; treating it as empty")
        children = []
      }
      synchronizedFolders[root.uuid] = files
      return PIF.Group(
        guid: loaded.guid(root),
        name: root.name ?? root.path,
        path: root.path ?? "",
        sourceTree: Self.sourceTree(root.sourceTree),
        children: children
      )
    }

    // MARK: Build configurations

    private func buildConfigurations(_ list: XCConfigurationList?) -> [PIF.BuildConfiguration] {
      (list?.buildConfigurations ?? []).map { configuration in
        var baseReference: PIF.GUID?
        if let base = configuration.baseConfiguration {
          let guid = loaded.guid(base)
          if treeGUIDs.contains(guid) {
            baseReference = guid
          } else {
            diagnose(.warning, "Base configuration '\(base.path ?? base.uuid)' isn't in the project's file tree; ignoring it")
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
    static func buildSetting(_ value: Any) -> PIF.BuildSetting? {
      switch value {
        case let string as String: .string(string)
        case let strings as [String]: .array(strings)
        case let values as [Any]: .array(values.map { "\($0)" })
        case let bool as Bool: .string(bool ? "YES" : "NO")
        case let number as NSNumber: .string(number.stringValue)
        default: nil
      }
    }

    // MARK: Targets

    private func translate(_ target: PBXTarget) -> (PIF.Target, TranslatedWorkspace.TargetSummary) {
      let guid = loaded.guid(target)
      var dependencies: [PIF.Target.Dependency] = []
      for dependency in target.dependencies {
        if dependency.product != nil {
          diagnose(.error, "Depends on Swift package product '\(dependency.product?.productName ?? "?")'; Swift packages aren't supported yet", target: target)
          continue
        }
        guard let dependencyGUID = resolveDependency(dependency) else {
          diagnose(.error, "Can't resolve dependency '\(dependency.name ?? dependency.uuid)' (not in any loaded project)", target: target)
          continue
        }
        dependencies.append(
          PIF.Target.Dependency(
            target: dependencyGUID,
            platformFilters: Self.platformFilters(dependency.platformFilter, dependency.platformFilters)))
      }

      let kind: PIF.Target.Kind
      var productType: String?
      var productFileName: String?
      switch target {
        case let legacy as PBXLegacyTarget:
          kind = .external(
            toolPath: legacy.buildToolPath ?? "/usr/bin/make",
            arguments: legacy.buildArgumentsString ?? "$(ACTION)",
            workingDirectory: legacy.buildWorkingDirectory ?? "",
            passBuildSettingsInEnvironment: legacy.passBuildSettingsInEnvironment
          )
        case is PBXAggregateTarget:
          kind = .aggregate
        default:
          productType = target.productType?.rawValue
          if productType == nil || productType!.isEmpty {
            diagnose(.error, "Target has no product type", target: target)
            productType = "com.apple.product-type.tool"
          }
          productFileName = target.product?.path
          kind = .standard(
            productType: productType!,
            productReference: PIF.Target.ProductReference(
              guid: "\(guid)-product",
              // Derived from build settings when the project doesn't record it.
              name: productFileName ?? "$(FULL_PRODUCT_NAME)"
            )
          )
      }

      var phases = target.buildPhases.compactMap { phase in translate(phase, of: target) }
      if !(target is PBXLegacyTarget) {
        addSynchronizedBuildFiles(to: &phases, target: target, productType: productType)
      }
      if options.metalSources == .copy {
        copyMetalSources(in: &phases, target: target)
      }
      if !options.includeDocumentationCatalogs {
        _ = removeSources(ofType: "folder.documentationcatalog", from: &phases)
      }

      let linkedTargets = phases.flatMap(\.buildFiles).compactMap { file -> PIF.GUID? in
        if case .targetProduct(let guid) = file.reference { return guid }
        return nil
      }

      let pifTarget = PIF.Target(
        guid: guid,
        name: target.name,
        kind: kind,
        buildConfigurations: buildConfigurations(target.buildConfigurationList),
        buildPhases: target is PBXLegacyTarget ? [] : phases,
        buildRules: target.buildRules.map(translate),
        dependencies: dependencies
      )
      let summary = TranslatedWorkspace.TargetSummary(
        guid: guid,
        name: target.name,
        productType: productType,
        productFileName: productFileName,
        dependencies: dependencies.map(\.target) + linkedTargets
      )
      return (pifTarget, summary)
    }

    private func resolveDependency(_ dependency: PBXTargetDependency) -> PIF.GUID? {
      if let target = dependency.target {
        return loaded.guid(target)
      }
      guard let proxy = dependency.targetProxy, let remote = Self.remoteID(proxy) else {
        return nil
      }
      return project(containing: proxy)?.guid(remote)
    }

    /// The project a container item proxy points into.
    private func project(containing proxy: PBXContainerItemProxy) -> LoadedProject? {
      switch proxy.containerPortal {
        case .project:
          return loaded
        case .fileReference(let reference):
          guard let path = loaded.elementPaths[reference.uuid] else { return nil }
          return projectsByPath[path.standardizedFileURL.path]
        case .unknownObject:
          return nil
      }
    }

    private static func remoteID(_ proxy: PBXContainerItemProxy) -> String? {
      switch proxy.remoteGlobalID {
        case .object(let object)?: object.uuid
        case .string(let string)?: string
        case nil: nil
      }
    }

    /// The GUID of the target producing `reference`'s product, if it's a
    /// product (local, or another project's via a reference proxy).
    private func producingTarget(of element: PBXFileElement) -> PIF.GUID? {
      if let target = productTargets[element.uuid] {
        return target
      }
      guard let proxy = (element as? PBXReferenceProxy)?.remote,
        let remote = Self.remoteID(proxy),
        let project = project(containing: proxy)
      else { return nil }
      // The remote ID names the product file reference; map it to its target.
      return project.project.targets.first { $0.product?.uuid == remote }.map(project.guid)
    }

    // MARK: Build phases

    private static func destinationSubfolder(_ spec: PBXCopyFilesBuildPhase.SubFolder?) -> String {
      switch spec {
        case .absolutePath?: "<absolute>"
        case .productsDirectory?: "<builtProductsDir>"
        case .wrapper?: "$(WRAPPER_NAME)"
        case .executables?: "$(EXECUTABLE_FOLDER_PATH)"
        case .resources?: "$(UNLOCALIZED_RESOURCES_FOLDER_PATH)"
        case .javaResources?: "$(JAVA_FOLDER_PATH)"
        case .frameworks?: "$(FRAMEWORKS_FOLDER_PATH)"
        case .sharedFrameworks?: "$(SHARED_FRAMEWORKS_FOLDER_PATH)"
        case .sharedSupport?: "$(SHARED_SUPPORT_FOLDER_PATH)"
        case .plugins?: "$(PLUGINS_FOLDER_PATH)"
        case .other?, nil: "<absolute>"
      }
    }

    private func translate(_ phase: PBXBuildPhase, of target: PBXTarget) -> PIF.BuildPhase? {
      let kind: PIF.BuildPhase.Kind
      switch phase {
        case is PBXSourcesBuildPhase: kind = .sources
        case is PBXHeadersBuildPhase: kind = .headers
        case is PBXFrameworksBuildPhase: kind = .frameworks
        case is PBXResourcesBuildPhase: kind = .resources
        case is PBXRezBuildPhase: kind = .rez
        case let copy as PBXCopyFilesBuildPhase:
          kind = .copyFiles(
            destinationSubfolder: Self.destinationSubfolder(copy.dstSubfolderSpec),
            destinationSubpath: copy.dstPath ?? ""
          )
        case let script as PBXShellScriptBuildPhase:
          kind = .shellScript(
            PIF.BuildPhase.ShellScript(
              name: script.name ?? "Run Script",
              shellPath: script.shellPath ?? "/bin/sh",
              scriptContents: script.shellScript ?? "",
              inputFilePaths: script.inputPaths,
              inputFileListPaths: script.inputFileListPaths ?? [],
              outputFilePaths: script.outputPaths,
              outputFileListPaths: script.outputFileListPaths ?? [],
              emitEnvironment: script.showEnvVarsInLog,
              alwaysOutOfDate: script.alwaysOutOfDate,
              dependencyFile: script.dependencyFile,
              originalObjectID: script.uuid
            ))
        default:
          diagnose(.warning, "Skipping unsupported build phase \(type(of: phase))", target: target)
          return nil
      }

      let files = (phase.files ?? []).compactMap { translate($0, in: target) }
      return PIF.BuildPhase(
        guid: loaded.guid(phase),
        kind: kind,
        buildFiles: files,
        runOnlyForDeploymentPostprocessing: phase.runOnlyForDeploymentPostprocessing
      )
    }

    private func translate(_ file: PBXBuildFile, in target: PBXTarget) -> PIF.BuildFile? {
      if let product = file.product {
        diagnose(.error, "Uses Swift package product '\(product.productName)'; Swift packages aren't supported yet", target: target)
        return nil
      }
      guard let element = file.file else {
        diagnose(.warning, "Skipping a build file with no file reference", target: target)
        return nil
      }

      let reference: PIF.BuildFile.Reference
      if let producer = producingTarget(of: element) {
        reference = .targetProduct(producer)
      } else if treeGUIDs.contains(loaded.guid(element)) {
        reference = .file(loaded.guid(element))
      } else {
        // Usually another project's product whose project isn't loaded;
        // building without it would just fail later, less clearly.
        diagnose(.error, "Can't resolve '\(element.path ?? element.uuid)' (not in any loaded project)", target: target)
        return nil
      }

      var buildFile = PIF.BuildFile(
        guid: loaded.guid(file),
        reference: reference,
        platformFilters: Self.platformFilters(file.platformFilter, file.platformFilters)
      )
      let settings = file.settings ?? [:]
      Self.apply(attributes: settings["ATTRIBUTES"] as? [String] ?? [], to: &buildFile)
      if let flags = settings["COMPILER_FLAGS"] as? String, !flags.isEmpty {
        buildFile.additionalCompilerOptions = flags
      }
      return buildFile
    }

    private static func apply(attributes: [String], to buildFile: inout PIF.BuildFile) {
      for attribute in attributes {
        switch attribute {
          case "Public": buildFile.headerVisibility = .public
          case "Private": buildFile.headerVisibility = .private
          case "Weak": buildFile.shouldLinkWeakly = true
          case "CodeSignOnCopy": buildFile.codeSignOnCopy = true
          case "RemoveHeadersOnCopy": buildFile.removeHeadersOnCopy = true
          default: break
        }
      }
    }

    /// Xcode's per-file platform filters (`ios`, `maccatalyst`, …) as PIF
    /// platform/environment pairs.
    static func platformFilters(_ single: String?, _ multiple: [String]?) -> [PIF.PlatformFilter] {
      let names = (multiple ?? []) + (single.map { [$0] } ?? [])
      return names.flatMap { name -> [PIF.PlatformFilter] in
        switch name {
          case "maccatalyst": [PIF.PlatformFilter(platform: "ios", environment: "maccatalyst")]
          case "macos", "driverkit": [PIF.PlatformFilter(platform: name)]
          case "ios", "tvos", "watchos", "xros":
            [PIF.PlatformFilter(platform: name), PIF.PlatformFilter(platform: name, environment: "simulator")]
          default: [PIF.PlatformFilter(platform: name)]
        }
      }
    }

    // MARK: Synchronised folders

    /// Adds build files for the files of the target's synchronised folders,
    /// mirroring Xcode: each file joins the phase its type implies unless an
    /// exception set excludes it or routes it to a specific phase.
    private func addSynchronizedBuildFiles(to phases: inout [PIF.BuildPhase], target: PBXTarget, productType: String?) {
      guard let roots = target.fileSystemSynchronizedGroups, !roots.isEmpty else { return }

      let wantsHeaders = productType.map(Self.productTypesWithHeaders.contains) ?? false
      let wantsResources = productType.map { !Self.productTypesWithoutResources.contains($0) } ?? false
      let infoPlists = (target.buildConfigurationList?.buildConfigurations ?? []).compactMap {
        $0.buildSettings["INFOPLIST_FILE"] as? String
      }

      func phaseIndex(_ kind: PIF.BuildPhase.Kind) -> Int {
        if let index = phases.firstIndex(where: { $0.kind == kind }) {
          return index
        }
        let guid = "\(loaded.guid(target))-synchronized-\(kind.typeIdentifier)"
        // Keep Xcode's usual order: headers, sources, frameworks, resources.
        let phase = PIF.BuildPhase(guid: guid, kind: kind)
        let order: [PIF.BuildPhase.Kind] = [.headers, .sources, .frameworks, .resources]
        let rank = order.firstIndex(of: kind) ?? order.count
        let insertion = phases.firstIndex { existing in (order.firstIndex(of: existing.kind) ?? -1) > rank } ?? phases.count
        phases.insert(phase, at: insertion)
        return insertion
      }

      for root in roots {
        let files = synchronizedFolders[root.uuid] ?? []
        var excluded: Set<String> = []
        var publicHeaders: Set<String> = []
        var privateHeaders: Set<String> = []
        var flags: [String: String] = [:]
        var attributes: [String: [String]] = [:]
        // Files routed to a specific phase (e.g. "Embed Frameworks").
        var routed: [String: (phase: PBXBuildPhase, attributes: [String])] = [:]

        for exception in root.exceptions ?? [] {
          switch exception {
            case let set as PBXFileSystemSynchronizedBuildFileExceptionSet where set.target === target:
              excluded.formUnion(set.membershipExceptions ?? [])
              publicHeaders.formUnion(set.publicHeaders ?? [])
              privateHeaders.formUnion(set.privateHeaders ?? [])
              flags.merge(set.additionalCompilerFlagsByRelativePath ?? [:]) { _, new in new }
              attributes.merge(set.attributesByRelativePath ?? [:]) { _, new in new }
            case let set as PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet:
              guard let phase = set.buildPhase, target.buildPhases.contains(where: { $0 === phase }) else { continue }
              for path in set.membershipExceptions ?? [] {
                routed[path] = (phase, set.attributesByRelativePath?[path] ?? [])
              }
            default:
              continue
          }
        }

        // Exception entries name files or folders (covering their contents).
        func covers(_ entry: String, _ path: String) -> Bool {
          path == entry || path.hasPrefix(entry + "/")
        }
        func matches(_ paths: Set<String>, _ path: String) -> Bool {
          paths.contains { covers($0, path) }
        }
        // The project-relative path of a file in this folder, for comparing
        // against settings like INFOPLIST_FILE.
        let rootPath = root.path.map { $0 + "/" } ?? ""

        for file in files {
          let buildFileGUID = "\(loaded.guid(target))-\(file.guid)"
          var buildFile = PIF.BuildFile(guid: buildFileGUID, reference: .file(file.guid))

          // The most specific routing entry wins.
          if let entry = routed.keys.filter({ covers($0, file.relativePath) }).max(by: { $0.count < $1.count }),
            let route = routed[entry]
          {
            Self.apply(attributes: route.attributes, to: &buildFile)
            if let index = phases.firstIndex(where: { $0.guid == loaded.guid(route.phase) }) {
              phases[index].buildFiles.append(buildFile)
            }
            continue
          }
          guard !matches(excluded, file.relativePath) else { continue }
          guard !FileTypes.isConsumedThroughSettings(fileType: file.fileType) else { continue }
          // The target's Info.plist is processed, not copied as a resource.
          guard !infoPlists.contains(where: { $0.hasSuffix(rootPath + file.relativePath) }) else { continue }

          Self.apply(attributes: attributes[file.relativePath] ?? [], to: &buildFile)
          if let fileFlags = flags[file.relativePath] { buildFile.additionalCompilerOptions = fileFlags }

          switch FileTypes.defaultPhase(forFileType: file.fileType) {
            case .sources:
              phases[phaseIndex(.sources)].buildFiles.append(buildFile)
            case .headers:
              guard wantsHeaders else { continue }
              if matches(publicHeaders, file.relativePath) {
                buildFile.headerVisibility = .public
              } else if matches(privateHeaders, file.relativePath) {
                buildFile.headerVisibility = .private
              }
              phases[phaseIndex(.headers)].buildFiles.append(buildFile)
            case .frameworks:
              phases[phaseIndex(.frameworks)].buildFiles.append(buildFile)
            case .resources:
              guard wantsResources else { continue }
              phases[phaseIndex(.resources)].buildFiles.append(buildFile)
            case .none:
              continue
          }
        }
      }
    }

    /// Moves Metal sources from Compile Sources to Copy Bundle Resources (see
    /// ``XcodeProjTranslator/Options/MetalSources/copy``).
    private func copyMetalSources(in phases: inout [PIF.BuildPhase], target: PBXTarget) {
      let moved = removeSources(ofType: "sourcecode.metal", from: &phases)
      guard !moved.isEmpty else { return }
      if let resources = phases.firstIndex(where: { $0.kind == .resources }) {
        phases[resources].buildFiles += moved
      } else {
        phases.append(PIF.BuildPhase(guid: "\(loaded.guid(target))-metal-sources", kind: .resources, buildFiles: moved))
      }
    }

    /// Removes the build files of the given file type from every Compile
    /// Sources phase, returning them.
    private func removeSources(ofType fileType: String, from phases: inout [PIF.BuildPhase]) -> [PIF.BuildFile] {
      var matching: Set<PIF.GUID> = []
      for file in loaded.project.mainGroup.map(Self.fileReferences) ?? [] {
        if Self.xcodeFileType(of: file) == fileType { matching.insert(loaded.guid(file)) }
      }
      for file in synchronizedFolders.values.joined() where file.fileType == fileType {
        matching.insert(file.guid)
      }

      var removed: [PIF.BuildFile] = []
      for index in phases.indices where phases[index].kind == .sources {
        phases[index].buildFiles.removeAll { file in
          guard case .file(let guid) = file.reference, matching.contains(guid) else { return false }
          removed.append(file)
          return true
        }
      }
      return removed
    }

    private static func fileReferences(in group: PBXGroup) -> [PBXFileReference] {
      group.children.flatMap { child -> [PBXFileReference] in
        if let file = child as? PBXFileReference { return [file] }
        if let group = child as? PBXGroup { return fileReferences(in: group) }
        return []
      }
    }

    static let productTypesWithHeaders: Set<String> = [
      "com.apple.product-type.framework", "com.apple.product-type.framework.static",
      "com.apple.product-type.library.static", "com.apple.product-type.library.dynamic",
    ]

    static let productTypesWithoutResources: Set<String> = [
      "com.apple.product-type.tool", "com.apple.product-type.library.static",
      "com.apple.product-type.library.dynamic", "com.apple.product-type.objfile",
    ]

    // MARK: Build rules

    private func translate(_ rule: PBXBuildRule) -> PIF.BuildRule {
      let input: PIF.BuildRule.Input =
        rule.fileType == "pattern.proxy"
        ? .filePatterns(rule.filePatterns ?? "") : .fileType(rule.fileType)
      let action: PIF.BuildRule.Action =
        rule.compilerSpec == "com.apple.compilers.proxy.script"
        ? .script(
          contents: rule.script ?? "",
          inputFilePaths: rule.inputFiles ?? [],
          inputFileListPaths: [],
          outputFilePaths: rule.outputFiles,
          outputFileListPaths: [],
          outputFilesCompilerFlags: rule.outputFilesCompilerFlags ?? [],
          runOncePerArchitecture: rule.runOncePerArchitecture ?? true
        )
        : .compiler(rule.compilerSpec)
      return PIF.BuildRule(guid: loaded.guid(rule), name: rule.name ?? "Build rule", input: input, action: action)
    }
  }
#endif
