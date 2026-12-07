import Foundation
internal import SWBProtocol

extension PIF {
  /// An error encoding a PIF.
  public enum EncodingError: Error, CustomStringConvertible {
    case failedToEncode(cause: any Error)

    public var description: String {
      switch self {
        case .failedToEncode(let cause):
          "Failed to encode the PIF: \(cause)"
      }
    }
  }

  /// A short, stable hash (64-bit FNV-1a, hex), used for PIF object
  /// signatures and for GUIDs derived from paths.
  public static func stableHash(_ bytes: some Sequence<UInt8>) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in bytes {
      hash ^= UInt64(byte)
      hash &*= 0x0000_0100_0000_01b3
    }
    return String(hash, radix: 16)
  }

  public static func stableHash(_ string: String) -> String {
    stableHash(string.utf8)
  }
}

extension PIF.Workspace {
  /// The PIF schema version of the linked swift-build. It only appears in
  /// signatures, by Xcode's convention.
  public static let schemaVersion: Int = PIFObject.supportedPIFEncodingSchemaVersion

  /// The top-level PIF, as JSON: a flat array of `{type, signature, contents}`
  /// objects, the workspace first. High-level objects refer to each other by
  /// signature (workspace → projects → targets), and signatures are content
  /// hashes, so unchanged objects keep their signatures between builds.
  public func encodedPIF(prettyPrinted: Bool = false) throws(PIF.EncodingError) -> Data {
    // Sorted keys make the encoding (and so the signatures) deterministic.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

    func encode(_ value: some Encodable) throws(PIF.EncodingError) -> Data {
      do {
        return try encoder.encode(value)
      } catch {
        throw .failedToEncode(cause: error)
      }
    }

    func object(
      _ type: PIFObjectType,
      _ contents: TopLevelObject.Contents
    ) throws(PIF.EncodingError) -> TopLevelObject {
      let hash = PIF.stableHash(try encode(contents))
      let signature = "\(type.rawValue.uppercased())@v\(Self.schemaVersion)_\(hash)"
      return TopLevelObject(type: type.rawValue, signature: signature, contents: contents)
    }

    var projectObjects: [TopLevelObject] = []
    var targetObjects: [TopLevelObject] = []
    for project in projects {
      let targets = try project.targets.map { (target) throws(PIF.EncodingError) in
        try object(.target, .target(target))
      }
      targetObjects += targets
      let contents = ProjectContents(project: project, targetSignatures: targets.map(\.signature))
      projectObjects.append(try object(.project, .project(contents)))
    }
    let contents = WorkspaceContents(
      workspace: self,
      projectSignatures: projectObjects.map(\.signature)
    )
    let workspace = try object(.workspace, .workspace(contents))

    if prettyPrinted {
      encoder.outputFormatting.insert(.prettyPrinted)
    }
    return try encode([workspace] + projectObjects + targetObjects)
  }
}

// MARK: Top-level objects

private struct TopLevelObject: Encodable {
  enum Contents: Encodable {
    case workspace(WorkspaceContents)
    case project(ProjectContents)
    case target(PIF.Target)

    func encode(to encoder: any Encoder) throws {
      switch self {
        case .workspace(let contents): try contents.encode(to: encoder)
        case .project(let contents): try contents.encode(to: encoder)
        case .target(let target): try target.encode(to: encoder)
      }
    }
  }

  var type: String
  var signature: String
  var contents: Contents
}

private struct WorkspaceContents: Encodable {
  var workspace: PIF.Workspace
  var projectSignatures: [String]

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(workspace.guid, for: PIFKey_guid)
    try container.encode(workspace.name, for: PIFKey_name)
    try container.encode(workspace.path, for: PIFKey_path)
    try container.encode(projectSignatures, for: PIFKey_Workspace_projects)
  }
}

private struct ProjectContents: Encodable {
  var project: PIF.Project
  var targetSignatures: [String]

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(project.guid, for: PIFKey_guid)
    try container.encode(project.name, for: PIFKey_Project_name)
    try container.encode(project.path, for: PIFKey_path)
    try container.encode(project.projectDirectory, for: PIFKey_Project_projectDirectory)
    try container.encodePIFBool(false, for: PIFKey_Project_isPackage)
    try container.encode(
      project.defaultConfigurationName,
      for: PIFKey_Project_defaultConfigurationName
    )
    try container.encode(project.buildConfigurations, for: PIFKey_buildConfigurations)
    try container.encode(PIF.Reference.group(project.groupTree), for: PIFKey_Project_groupTree)
    try container.encode(targetSignatures, for: PIFKey_Project_targets)
    try container.encodeIfPresent(project.developmentRegion, for: PIFKey_Project_developmentRegion)
    if !project.knownRegions.isEmpty {
      try container.encode(project.knownRegions, for: PIFKey_Project_knownRegions)
    }
  }
}

// MARK: Keys

/// A PIF key; always one of swift-build's `PIFKey_*` constants.
private struct PIFCodingKey: CodingKey {
  var stringValue: String
  var intValue: Int? { nil }

  init(_ key: String) { stringValue = key }
  init?(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { nil }
}

extension KeyedEncodingContainer<PIFCodingKey> {
  fileprivate mutating func encode(_ value: some Encodable, for key: String) throws {
    try encode(value, forKey: PIFCodingKey(key))
  }

  fileprivate mutating func encodeIfPresent(_ value: (some Encodable)?, for key: String) throws {
    try encodeIfPresent(value, forKey: PIFCodingKey(key))
  }

  /// PIF encodes booleans as the strings `"true"`/`"false"`.
  fileprivate mutating func encodePIFBool(_ value: Bool, for key: String) throws {
    try encode(value ? "true" : "false", forKey: PIFCodingKey(key))
  }
}

// MARK: References

extension PIF.Reference: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    switch self {
      case .group(let group):
        try encode(group, type: "group", to: &container)
      case .variantGroup(let group):
        try encode(group, type: "variantGroup", to: &container)
      case .versionGroup(let group):
        try encode(group, type: "versionGroup", to: &container)
      case .file(let file):
        try container.encode("file", for: PIFKey_type)
        try container.encode(file.guid, for: PIFKey_guid)
        try container.encode(file.sourceTree.rawValue, for: PIFKey_Reference_sourceTree)
        try container.encode(file.path, for: PIFKey_path)
        try container.encode(file.fileType, for: PIFKey_Reference_fileType)
        try container.encodeIfPresent(file.name, for: PIFKey_name)
        try container.encodeIfPresent(
          file.regionVariantName,
          for: PIFKey_Reference_regionVariantName
        )
        try container.encodeIfPresent(file.fileTextEncoding, for: PIFKey_Reference_fileTextEncoding)
    }
  }

  private func encode(
    _ group: PIF.Group,
    type: String,
    to container: inout KeyedEncodingContainer<PIFCodingKey>
  ) throws {
    try container.encode(type, for: PIFKey_type)
    try container.encode(group.guid, for: PIFKey_guid)
    // The loader requires `name` on groups and variant groups.
    try container.encode(group.name ?? (group.path as NSString).lastPathComponent, for: PIFKey_name)
    try container.encode(group.sourceTree.rawValue, for: PIFKey_Reference_sourceTree)
    try container.encode(group.path, for: PIFKey_path)
    try container.encode(group.children, for: PIFKey_Reference_children)
  }
}

// MARK: Build configurations

extension PIF.BuildConfiguration: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(guid, for: PIFKey_guid)
    try container.encode(name, for: PIFKey_name)
    try container.encode(buildSettings, for: PIFKey_BuildConfiguration_buildSettings)
    try container.encodeIfPresent(
      baseConfigurationFileReference,
      for: PIFKey_BuildConfiguration_baseConfigurationFileReference
    )
  }
}

extension PIF.BuildSetting: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
      case .string(let value): try container.encode(value)
      case .array(let values): try container.encode(values)
    }
  }
}

extension PIF.PlatformFilter: Encodable {
  public func encode(to encoder: any Encoder) throws {
    // swift-build has no constants for these two.
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(platform, for: "platform")
    if !environment.isEmpty {
      try container.encode(environment, for: "environment")
    }
  }
}

// MARK: Targets

extension PIF.Target: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(guid, for: PIFKey_guid)
    try container.encode(name, for: PIFKey_name)
    try container.encode(buildConfigurations, for: PIFKey_buildConfigurations)
    try container.encode(buildPhases, for: PIFKey_Target_buildPhases)
    try container.encode(buildRules, for: PIFKey_Target_buildRules)
    try container.encode([String](), for: PIFKey_Target_customTasks)
    try container.encode(dependencies, for: PIFKey_Target_dependencies)

    switch kind {
      case .standard(let productType, let productReference):
        try container.encode("standard", for: PIFKey_type)
        try container.encode(productType, for: PIFKey_Target_productTypeIdentifier)
        try container.encodePIFBool(true, for: PIFKey_Target_approvedByUser)
        try container.encodeIfPresent(productReference, for: PIFKey_Target_productReference)
      case .aggregate:
        try container.encode("aggregate", for: PIFKey_type)
      case .external(let toolPath, let arguments, let workingDirectory, let passBuildSettings):
        try container.encode("external", for: PIFKey_type)
        try container.encode(toolPath, for: PIFKey_ExternalTarget_toolPath)
        try container.encode(arguments, for: PIFKey_ExternalTarget_arguments)
        try container.encode(workingDirectory, for: PIFKey_ExternalTarget_workingDirectory)
        try container.encodePIFBool(
          passBuildSettings,
          for: PIFKey_ExternalTarget_passBuildSettingsInEnvironment
        )
    }
  }
}

extension PIF.Target.ProductReference: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode("file", for: PIFKey_type)
    try container.encode(guid, for: PIFKey_guid)
    try container.encode(name, for: PIFKey_name)
  }
}

extension PIF.Target.Dependency: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(target, for: PIFKey_guid)
    try container.encode(platformFilters.sorted(), for: PIFKey_platformFilters)
  }
}

// MARK: Build phases

extension PIF.BuildPhase: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(kind.typeIdentifier, for: PIFKey_type)
    try container.encode(guid, for: PIFKey_guid)
    try container.encode(buildFiles, for: PIFKey_BuildPhase_buildFiles)

    switch kind {
      case .sources, .headers, .frameworks, .resources, .rez:
        break
      case .copyFiles(let destinationSubfolder, let destinationSubpath):
        try container.encode(destinationSubfolder, for: PIFKey_BuildPhase_destinationSubfolder)
        try container.encode(destinationSubpath, for: PIFKey_BuildPhase_destinationSubpath)
        try container.encodePIFBool(
          runOnlyForDeploymentPostprocessing,
          for: PIFKey_BuildPhase_runOnlyForDeploymentPostprocessing
        )
      case .shellScript(let script):
        try container.encode(script.name, for: PIFKey_BuildPhase_name)
        try container.encode(script.shellPath, for: PIFKey_BuildPhase_shellPath)
        try container.encode(script.scriptContents, for: PIFKey_BuildPhase_scriptContents)
        try container.encode(script.inputFilePaths, for: PIFKey_BuildPhase_inputFilePaths)
        try container.encode(script.inputFileListPaths, for: PIFKey_BuildPhase_inputFileListPaths)
        try container.encode(script.outputFilePaths, for: PIFKey_BuildPhase_outputFilePaths)
        try container.encode(
          script.outputFileListPaths,
          for: PIFKey_BuildPhase_outputFileListPaths
        )
        try container.encodePIFBool(script.emitEnvironment, for: PIFKey_BuildPhase_emitEnvironment)
        try container.encodePIFBool(script.alwaysOutOfDate, for: PIFKey_BuildPhase_alwaysOutOfDate)
        try container.encodePIFBool(
          runOnlyForDeploymentPostprocessing,
          for: PIFKey_BuildPhase_runOnlyForDeploymentPostprocessing
        )
        try container.encode(script.originalObjectID, for: PIFKey_BuildPhase_originalObjectID)
        try container.encode("basedOnBuildSetting", for: PIFKey_BuildPhase_sandboxingOverride)
        if let dependencyFile = script.dependencyFile {
          try container.encode("makefile", for: PIFKey_BuildPhase_dependencyFileFormat)
          try container.encode([dependencyFile], for: PIFKey_BuildPhase_dependencyFilePaths)
        }
    }
  }
}

extension PIF.BuildFile: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(guid, for: PIFKey_guid)
    try container.encode(platformFilters.sorted(), for: PIFKey_platformFilters)
    switch reference {
      case .file(let guid):
        try container.encode(guid, for: PIFKey_BuildFile_fileReference)
      case .targetProduct(let guid):
        try container.encode(guid, for: PIFKey_BuildFile_targetReference)
    }
    try container.encodeIfPresent(headerVisibility?.rawValue, for: PIFKey_BuildFile_headerVisibility)
    try container.encodeIfPresent(
      additionalCompilerOptions,
      for: PIFKey_BuildFile_additionalCompilerOptions
    )
    // Only emitted when set, as Xcode does.
    if codeSignOnCopy {
      try container.encodePIFBool(true, for: PIFKey_BuildFile_codeSignOnCopy)
    }
    if removeHeadersOnCopy {
      try container.encodePIFBool(true, for: PIFKey_BuildFile_removeHeadersOnCopy)
    }
    if shouldLinkWeakly {
      try container.encodePIFBool(true, for: PIFKey_BuildFile_shouldLinkWeakly)
    }
  }
}

// MARK: Build rules

extension PIF.BuildRule: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: PIFCodingKey.self)
    try container.encode(guid, for: PIFKey_guid)
    try container.encode(name, for: PIFKey_name)
    switch input {
      case .fileType(let identifier):
        try container.encode(identifier, for: PIFKey_BuildRule_fileTypeIdentifier)
      case .filePatterns(let patterns):
        try container.encode(
          PIFKey_BuildRule_fileTypeIdentifier_pattern_proxy,
          for: PIFKey_BuildRule_fileTypeIdentifier
        )
        try container.encode(patterns, for: PIFKey_BuildRule_filePatterns)
    }
    switch action {
      case .compiler(let identifier):
        try container.encode(identifier, for: PIFKey_BuildRule_compilerSpecificationIdentifier)
      case .script(
        let contents, let inputs, let inputLists, let outputs, let outputLists, let flags,
        let perArchitecture
      ):
        try container.encode(
          PIFKey_BuildRule_compilerSpecificationIdentifier_com_apple_compilers_proxy_script,
          for: PIFKey_BuildRule_compilerSpecificationIdentifier
        )
        try container.encode(contents, for: PIFKey_BuildRule_scriptContents)
        try container.encode(inputs, for: PIFKey_BuildRule_inputFilePaths)
        try container.encode(inputLists, for: PIFKey_BuildRule_inputFileListPaths)
        try container.encode(outputs, for: PIFKey_BuildRule_outputFilePaths)
        try container.encode(outputLists, for: PIFKey_BuildRule_outputFileListPaths)
        // One flag list per output file, index-aligned with the outputs.
        try container.encode(flags.map { [$0] }, for: PIFKey_BuildRule_outputFilesCompilerFlags)
        try container.encodePIFBool(perArchitecture, for: PIFKey_BuildRule_runOncePerArchitecture)
    }
  }
}
