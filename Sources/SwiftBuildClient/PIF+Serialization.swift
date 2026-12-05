import Foundation

extension PIF.Workspace {
  /// The PIF schema version the emitted objects follow (identical in swift-build
  /// 6.3, 6.4 and main). It only appears in signatures, by Xcode's convention.
  public static let schemaVersion = 12

  /// The top-level PIF: a flat array of `{type, signature, contents}` objects,
  /// the workspace first. High-level objects refer to each other by signature
  /// (workspace → projects → targets), and signatures are content hashes, so
  /// unchanged objects keep their signatures between builds.
  public func pifJSON() -> JSON {
    func sign(_ kind: String, _ contents: JSON) -> String {
      "\(kind)@v\(Self.schemaVersion)_\(contents.contentHash)"
    }

    var projectObjects: [JSON] = []
    var targetObjects: [JSON] = []
    var projectSignatures: [JSON] = []

    for project in projects {
      var targetSignatures: [JSON] = []
      for target in project.targets {
        let contents = target.json
        let signature = sign("TARGET", contents)
        targetSignatures.append(.string(signature))
        targetObjects.append(["type": "target", "signature": .string(signature), "contents": contents])
      }

      let contents = project.json(targetSignatures: targetSignatures)
      let signature = sign("PROJECT", contents)
      projectSignatures.append(.string(signature))
      projectObjects.append(["type": "project", "signature": .string(signature), "contents": contents])
    }

    let contents: JSON = [
      PIF.Key.guid: .string(guid),
      PIF.Key.name: .string(name),
      PIF.Key.path: .string(path),
      PIF.Key.projects: .array(projectSignatures),
    ]
    let signature = sign("WORKSPACE", contents)
    let workspace: JSON = ["type": "workspace", "signature": .string(signature), "contents": contents]
    return .array([workspace] + projectObjects + targetObjects)
  }
}

extension PIF.Project {
  func json(targetSignatures: [JSON]) -> JSON {
    var object: [String: JSON] = [
      PIF.Key.guid: .string(guid),
      PIF.Key.projectName: .string(name),
      PIF.Key.path: .string(path),
      PIF.Key.projectDirectory: .string(projectDirectory),
      PIF.Key.projectIsPackage: .pifBool(false),
      PIF.Key.defaultConfigurationName: .string(defaultConfigurationName),
      PIF.Key.buildConfigurations: .array(buildConfigurations.map(\.json)),
      PIF.Key.groupTree: PIF.Reference.group(groupTree).json,
      PIF.Key.targets: .array(targetSignatures),
    ]
    if let developmentRegion {
      object[PIF.Key.developmentRegion] = .string(developmentRegion)
    }
    if !knownRegions.isEmpty {
      object[PIF.Key.knownRegions] = .array(knownRegions.map(JSON.string))
    }
    return .object(object)
  }
}

extension PIF.Reference {
  var json: JSON {
    switch self {
      case .group(let group): group.json(type: "group")
      case .variantGroup(let group): group.json(type: "variantGroup")
      case .versionGroup(let group): group.json(type: "versionGroup")
      case .file(let file): file.json
    }
  }
}

extension PIF.Group {
  func json(type: String) -> JSON {
    // The loader requires `name` on groups and variant groups.
    let name = name ?? (path as NSString).lastPathComponent
    return [
      PIF.Key.type: .string(type),
      PIF.Key.guid: .string(guid),
      PIF.Key.name: .string(name),
      PIF.Key.sourceTree: .string(sourceTree.rawValue),
      PIF.Key.path: .string(path),
      PIF.Key.children: .array(children.map(\.json)),
    ]
  }
}

extension PIF.FileReference {
  var json: JSON {
    var object: [String: JSON] = [
      PIF.Key.type: "file",
      PIF.Key.guid: .string(guid),
      PIF.Key.sourceTree: .string(sourceTree.rawValue),
      PIF.Key.path: .string(path),
      PIF.Key.fileType: .string(fileType),
    ]
    if let name { object[PIF.Key.name] = .string(name) }
    if let regionVariantName { object[PIF.Key.regionVariantName] = .string(regionVariantName) }
    if let fileTextEncoding { object[PIF.Key.fileTextEncoding] = .string(fileTextEncoding) }
    return .object(object)
  }
}

extension PIF.BuildConfiguration {
  var json: JSON {
    var object: [String: JSON] = [
      PIF.Key.guid: .string(guid),
      PIF.Key.name: .string(name),
      PIF.Key.buildSettings: .object(buildSettings.mapValues(\.json)),
    ]
    if let baseConfigurationFileReference {
      object[PIF.Key.baseConfigurationFileReference] = .string(baseConfigurationFileReference)
    }
    return .object(object)
  }
}

extension PIF.BuildSetting {
  var json: JSON {
    switch self {
      case .string(let value): .string(value)
      case .array(let values): .array(values.map(JSON.string))
    }
  }
}

extension Array where Element == PIF.PlatformFilter {
  var json: JSON {
    .array(sorted().map { filter in
      var object: [String: JSON] = ["platform": .string(filter.platform)]
      if !filter.environment.isEmpty {
        object["environment"] = .string(filter.environment)
      }
      return .object(object)
    })
  }
}

extension PIF.Target {
  var json: JSON {
    var object: [String: JSON] = [
      PIF.Key.guid: .string(guid),
      PIF.Key.name: .string(name),
      PIF.Key.buildConfigurations: .array(buildConfigurations.map(\.json)),
      PIF.Key.buildPhases: .array(buildPhases.map(\.json)),
      PIF.Key.buildRules: .array(buildRules.map(\.json)),
      PIF.Key.customTasks: [],
      PIF.Key.dependencies: .array(dependencies.map { dependency in
        [PIF.Key.guid: .string(dependency.target), PIF.Key.platformFilters: dependency.platformFilters.json]
      }),
    ]

    switch kind {
      case .standard(let productType, let productReference):
        object[PIF.Key.type] = "standard"
        object[PIF.Key.productTypeIdentifier] = .string(productType)
        object[PIF.Key.approvedByUser] = .pifBool(true)
        if let productReference {
          object[PIF.Key.productReference] = [
            PIF.Key.type: "file",
            PIF.Key.guid: .string(productReference.guid),
            PIF.Key.name: .string(productReference.name),
          ]
        }
      case .aggregate:
        object[PIF.Key.type] = "aggregate"
      case .external(let toolPath, let arguments, let workingDirectory, let passBuildSettings):
        object[PIF.Key.type] = "external"
        object[PIF.Key.toolPath] = .string(toolPath)
        object[PIF.Key.arguments] = .string(arguments)
        object[PIF.Key.workingDirectory] = .string(workingDirectory)
        object[PIF.Key.passBuildSettingsInEnvironment] = .pifBool(passBuildSettings)
    }
    return .object(object)
  }
}

extension PIF.BuildPhase {
  var json: JSON {
    var object: [String: JSON] = [
      PIF.Key.type: .string(kind.typeIdentifier),
      PIF.Key.guid: .string(guid),
      PIF.Key.buildFiles: .array(buildFiles.map(\.json)),
    ]

    switch kind {
      case .sources, .headers, .frameworks, .resources, .rez:
        break
      case .copyFiles(let destinationSubfolder, let destinationSubpath):
        object[PIF.Key.destinationSubfolder] = .string(destinationSubfolder)
        object[PIF.Key.destinationSubpath] = .string(destinationSubpath)
        object[PIF.Key.runOnlyForDeploymentPostprocessing] = .pifBool(runOnlyForDeploymentPostprocessing)
      case .shellScript(let script):
        object[PIF.Key.name] = .string(script.name)
        object[PIF.Key.shellPath] = .string(script.shellPath)
        object[PIF.Key.scriptContents] = .string(script.scriptContents)
        object[PIF.Key.inputFilePaths] = .array(script.inputFilePaths.map(JSON.string))
        object[PIF.Key.inputFileListPaths] = .array(script.inputFileListPaths.map(JSON.string))
        object[PIF.Key.outputFilePaths] = .array(script.outputFilePaths.map(JSON.string))
        object[PIF.Key.outputFileListPaths] = .array(script.outputFileListPaths.map(JSON.string))
        object[PIF.Key.emitEnvironment] = .pifBool(script.emitEnvironment)
        object[PIF.Key.alwaysOutOfDate] = .pifBool(script.alwaysOutOfDate)
        object[PIF.Key.runOnlyForDeploymentPostprocessing] = .pifBool(runOnlyForDeploymentPostprocessing)
        object[PIF.Key.originalObjectID] = .string(script.originalObjectID)
        object[PIF.Key.sandboxingOverride] = "basedOnBuildSetting"
        if let dependencyFile = script.dependencyFile {
          object[PIF.Key.dependencyFileFormat] = "makefile"
          object[PIF.Key.dependencyFilePaths] = [.string(dependencyFile)]
        }
    }
    return .object(object)
  }
}

extension PIF.BuildFile {
  var json: JSON {
    var object: [String: JSON] = [
      PIF.Key.guid: .string(guid),
      PIF.Key.platformFilters: platformFilters.json,
    ]
    switch reference {
      case .file(let guid): object[PIF.Key.fileReference] = .string(guid)
      case .targetProduct(let guid): object[PIF.Key.targetReference] = .string(guid)
    }
    if let headerVisibility { object[PIF.Key.headerVisibility] = .string(headerVisibility.rawValue) }
    if let additionalCompilerOptions {
      object[PIF.Key.additionalCompilerOptions] = .string(additionalCompilerOptions)
    }
    if codeSignOnCopy { object[PIF.Key.codeSignOnCopy] = .pifBool(true) }
    if removeHeadersOnCopy { object[PIF.Key.removeHeadersOnCopy] = .pifBool(true) }
    if shouldLinkWeakly { object[PIF.Key.shouldLinkWeakly] = .pifBool(true) }
    return .object(object)
  }
}

extension PIF.BuildRule {
  var json: JSON {
    var object: [String: JSON] = [PIF.Key.guid: .string(guid), PIF.Key.name: .string(name)]
    switch input {
      case .fileType(let identifier):
        object[PIF.Key.fileTypeIdentifier] = .string(identifier)
      case .filePatterns(let patterns):
        object[PIF.Key.fileTypeIdentifier] = "pattern.proxy"
        object[PIF.Key.filePatterns] = .string(patterns)
    }
    switch action {
      case .compiler(let identifier):
        object[PIF.Key.compilerSpecificationIdentifier] = .string(identifier)
      case .script(let contents, let inputs, let inputLists, let outputs, let outputLists, let flags, let perArch):
        object[PIF.Key.compilerSpecificationIdentifier] = "com.apple.compilers.proxy.script"
        object[PIF.Key.scriptContents] = .string(contents)
        object[PIF.Key.inputFilePaths] = .array(inputs.map(JSON.string))
        object[PIF.Key.inputFileListPaths] = .array(inputLists.map(JSON.string))
        object[PIF.Key.outputFilePaths] = .array(outputs.map(JSON.string))
        object[PIF.Key.outputFileListPaths] = .array(outputLists.map(JSON.string))
        // One flag list per output file, index-aligned with the outputs.
        object[PIF.Key.outputFilesCompilerFlags] = .array(flags.map { [.string($0)] })
        object[PIF.Key.runOncePerArchitecture] = .pifBool(perArch)
    }
    return .object(object)
  }
}
