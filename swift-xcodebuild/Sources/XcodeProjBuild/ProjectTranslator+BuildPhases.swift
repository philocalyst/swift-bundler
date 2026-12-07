#if canImport(XcodeProj)
  import Foundation
  import SwiftBuildPIF
  import XcodeProj

  extension ProjectTranslator {
    // MARK: Build phases

    static func destinationSubfolder(_ spec: PBXCopyFilesBuildPhase.SubFolder?) -> String {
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

    /// The same destinations as ``destinationSubfolder(_:)``, from Xcode 26's
    /// string-valued `dstSubfolder`, which replaces `dstSubfolderSpec`.
    static func destinationSubfolder(named name: String) -> String? {
      switch name {
        case "AbsolutePath": destinationSubfolder(.absolutePath)
        case "ProductsDirectory": destinationSubfolder(.productsDirectory)
        case "Wrapper": destinationSubfolder(.wrapper)
        case "Executables": destinationSubfolder(.executables)
        case "Resources": destinationSubfolder(.resources)
        case "JavaResources": destinationSubfolder(.javaResources)
        case "Frameworks": destinationSubfolder(.frameworks)
        case "SharedFrameworks": destinationSubfolder(.sharedFrameworks)
        case "SharedSupport": destinationSubfolder(.sharedSupport)
        case "PlugIns": destinationSubfolder(.plugins)
        case "Other": destinationSubfolder(.other)
        default: nil
      }
    }

    private func destinationSubfolder(of phase: PBXCopyFilesBuildPhase, in target: PBXTarget) -> String {
      guard let name = loaded.copyFilesDestinations[phase.uuid] else {
        return Self.destinationSubfolder(phase.dstSubfolderSpec)
      }
      guard let subfolder = Self.destinationSubfolder(named: name) else {
        let phaseName = phase.name ?? "Copy Files"
        diagnose(
          .warning,
          "Unknown destination '\(name)' in '\(phaseName)'; copying to the absolute path instead",
          target: target
        )
        return Self.destinationSubfolder(.other)
      }
      return subfolder
    }

    func translate(_ phase: PBXBuildPhase, of target: PBXTarget) -> PIF.BuildPhase? {
      let kind: PIF.BuildPhase.Kind
      switch phase {
        case is PBXSourcesBuildPhase: kind = .sources
        case is PBXHeadersBuildPhase: kind = .headers
        case is PBXFrameworksBuildPhase: kind = .frameworks
        case is PBXResourcesBuildPhase: kind = .resources
        case is PBXRezBuildPhase: kind = .rez
        case let copy as PBXCopyFilesBuildPhase:
          kind = .copyFiles(
            destinationSubfolder: destinationSubfolder(of: copy, in: target),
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
            )
          )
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

    func translate(_ file: PBXBuildFile, in target: PBXTarget) -> PIF.BuildFile? {
      if let product = file.product {
        diagnose(
          .error,
          "Uses Swift package product '\(product.productName)'; Swift packages aren't supported yet",
          target: target
        )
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
        diagnose(
          .error,
          "Can't resolve '\(element.path ?? element.uuid)' (not in any loaded project)",
          target: target
        )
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

    static func apply(attributes: [String], to buildFile: inout PIF.BuildFile) {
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
            [
              PIF.PlatformFilter(platform: name),
              PIF.PlatformFilter(platform: name, environment: "simulator")
            ]
          default: [PIF.PlatformFilter(platform: name)]
        }
      }
    }

    /// Moves Metal sources from Compile Sources to Copy Bundle Resources (see
    /// ``XcodeProjTranslator/Options/MetalSources/copy``).
    func copyMetalSources(in phases: inout [PIF.BuildPhase], target: PBXTarget) {
      let moved = removeSources(ofType: "sourcecode.metal", from: &phases)
      guard !moved.isEmpty else { return }
      if let resources = phases.firstIndex(where: { $0.kind == .resources }) {
        phases[resources].buildFiles += moved
      } else {
        phases.append(
          PIF.BuildPhase(
            guid: "\(loaded.guid(target))-metal-sources",
            kind: .resources,
            buildFiles: moved
          )
        )
      }
    }

    /// Removes the build files of the given file type from every Compile
    /// Sources phase, returning them.
    func removeSources(ofType fileType: String, from phases: inout [PIF.BuildPhase]) -> [
      PIF.BuildFile
    ] {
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

    static func fileReferences(in group: PBXGroup) -> [PBXFileReference] {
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
  }
#endif
