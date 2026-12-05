import Foundation

/// A model of swift-build's PIF ("Project Interchange Format"), the JSON form
/// in which IDEs and SwiftPM hand projects to swift-build.
///
/// Only the wire format matters to swift-build, so this is a plain value model
/// mirroring `SWBProjectModel` and `SWBCore/ProjectModel` (the producer and the
/// loader inside swift-build). Keys live in ``PIF/Key`` and nowhere else.
/// Booleans are encoded as the strings `"true"`/`"false"`, as swift-build
/// expects. See `README.md` in this directory for the format in one page.
public enum PIF {
  public typealias GUID = String

  /// Paths and most strings in PIF are build setting macro expressions
  /// (`$(SRCROOT)/…`). Escapes a literal string, such as a path read from the
  /// file system, so that it isn't expanded.
  public static func literal(_ string: String) -> String {
    string.replacingOccurrences(of: "$", with: "$$")
  }

  /// Exactly the keys of `SWBProtocol/PIFKeyConstants.swift` that are used.
  enum Key {
    static let guid = "guid", name = "name", path = "path", type = "type"
    static let buildConfigurations = "buildConfigurations"
    static let platformFilters = "platformFilters"
    static let projects = "projects"
    static let projectDirectory = "projectDirectory", projectName = "projectName"
    static let projectIsPackage = "projectIsPackage", targets = "targets"
    static let groupTree = "groupTree", defaultConfigurationName = "defaultConfigurationName"
    static let developmentRegion = "developmentRegion", knownRegions = "knownRegions"
    static let sourceTree = "sourceTree", fileType = "fileType", children = "children"
    static let regionVariantName = "regionVariantName", fileTextEncoding = "fileTextEncoding"
    static let productReference = "productReference", productTypeIdentifier = "productTypeIdentifier"
    static let dependencies = "dependencies", buildPhases = "buildPhases", buildRules = "buildRules"
    static let customTasks = "customTasks", approvedByUser = "approvedByUser"
    static let toolPath = "toolPath", arguments = "arguments", workingDirectory = "workingDirectory"
    static let passBuildSettingsInEnvironment = "passBuildSettingsInEnvironment"
    static let buildFiles = "buildFiles"
    static let destinationSubfolder = "destinationSubfolder", destinationSubpath = "destinationSubpath"
    static let runOnlyForDeploymentPostprocessing = "runOnlyForDeploymentPostprocessing"
    static let emitEnvironment = "emitEnvironment", sandboxingOverride = "sandboxingOverride"
    static let inputFilePaths = "inputFilePaths", inputFileListPaths = "inputFileListPaths"
    static let outputFilePaths = "outputFilePaths", outputFileListPaths = "outputFileListPaths"
    static let shellPath = "shellPath", scriptContents = "scriptContents"
    static let originalObjectID = "originalObjectID", alwaysOutOfDate = "alwaysOutOfDate"
    static let dependencyFileFormat = "dependencyFileFormat", dependencyFilePaths = "dependencyFilePaths"
    static let fileReference = "fileReference", targetReference = "targetReference"
    static let additionalCompilerOptions = "additionalCompilerOptions"
    static let headerVisibility = "headerVisibility", codeSignOnCopy = "codeSignOnCopy"
    static let removeHeadersOnCopy = "removeHeadersOnCopy", shouldLinkWeakly = "shouldLinkWeakly"
    static let fileTypeIdentifier = "fileTypeIdentifier", filePatterns = "filePatterns"
    static let compilerSpecificationIdentifier = "compilerSpecificationIdentifier"
    static let outputFilesCompilerFlags = "outputFilesCompilerFlags"
    static let runOncePerArchitecture = "runOncePerArchitecture"
    static let buildSettings = "buildSettings"
    static let baseConfigurationFileReference = "baseConfigurationFileReference"
    static let impartedBuildProperties = "impartedBuildProperties"
  }

  // MARK: Workspace and projects

  public struct Workspace: Sendable, Hashable {
    public var guid: GUID
    public var name: String
    /// The path of the workspace (or project) the PIF was generated from.
    public var path: String
    public var projects: [Project]

    public init(guid: GUID, name: String, path: String, projects: [Project]) {
      self.guid = guid
      self.name = name
      self.path = path
      self.projects = projects
    }
  }

  public struct Project: Sendable, Hashable {
    public var guid: GUID
    public var name: String
    /// The `.xcodeproj` path.
    public var path: String
    /// `SRCROOT`: the directory containing the project, plus `projectDirPath`.
    public var projectDirectory: String
    public var developmentRegion: String?
    public var knownRegions: [String]
    public var defaultConfigurationName: String
    public var buildConfigurations: [BuildConfiguration]
    public var groupTree: Group
    public var targets: [Target]

    public init(
      guid: GUID, name: String, path: String, projectDirectory: String,
      developmentRegion: String? = nil, knownRegions: [String] = [],
      defaultConfigurationName: String, buildConfigurations: [BuildConfiguration],
      groupTree: Group, targets: [Target]
    ) {
      self.guid = guid
      self.name = name
      self.path = path
      self.projectDirectory = projectDirectory
      self.developmentRegion = developmentRegion
      self.knownRegions = knownRegions
      self.defaultConfigurationName = defaultConfigurationName
      self.buildConfigurations = buildConfigurations
      self.groupTree = groupTree
      self.targets = targets
    }
  }

  // MARK: References

  /// How a reference's path is anchored. Arbitrary build settings (e.g.
  /// `SDKROOT`, `DEVELOPER_DIR`) are allowed, as in Xcode.
  public struct SourceTree: RawRepresentable, Sendable, Hashable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let group = SourceTree(rawValue: "<group>")
    public static let absolute = SourceTree(rawValue: "<absolute>")
    public static let sourceRoot = SourceTree(rawValue: "SOURCE_ROOT")
    public static let builtProductsDir = SourceTree(rawValue: "BUILT_PRODUCTS_DIR")
  }

  public indirect enum Reference: Sendable, Hashable {
    case group(Group)
    case variantGroup(Group)
    case versionGroup(Group)
    case file(FileReference)

    public var guid: GUID {
      switch self {
        case .group(let group), .variantGroup(let group), .versionGroup(let group): group.guid
        case .file(let file): file.guid
      }
    }
  }

  public struct Group: Sendable, Hashable {
    public var guid: GUID
    public var name: String?
    public var path: String
    public var sourceTree: SourceTree
    public var children: [Reference]

    public init(guid: GUID, name: String? = nil, path: String, sourceTree: SourceTree = .group, children: [Reference] = []) {
      self.guid = guid
      self.name = name
      self.path = path
      self.sourceTree = sourceTree
      self.children = children
    }
  }

  public struct FileReference: Sendable, Hashable {
    public var guid: GUID
    public var name: String?
    public var path: String
    public var sourceTree: SourceTree
    /// A file type identifier such as `sourcecode.c.objc`.
    public var fileType: String
    public var regionVariantName: String?
    public var fileTextEncoding: String?

    public init(
      guid: GUID, name: String? = nil, path: String, sourceTree: SourceTree = .group,
      fileType: String, regionVariantName: String? = nil, fileTextEncoding: String? = nil
    ) {
      self.guid = guid
      self.name = name
      self.path = path
      self.sourceTree = sourceTree
      self.fileType = fileType
      self.regionVariantName = regionVariantName
      self.fileTextEncoding = fileTextEncoding
    }
  }

  // MARK: Build configurations

  public enum BuildSetting: Sendable, Hashable {
    case string(String)
    case array([String])
  }

  public struct BuildConfiguration: Sendable, Hashable {
    public var guid: GUID
    public var name: String
    /// Keys may carry conditions, e.g. `OTHER_LDFLAGS[sdk=macosx*]`.
    public var buildSettings: [String: BuildSetting]
    /// The GUID of an `.xcconfig` file reference in the project's group tree.
    public var baseConfigurationFileReference: GUID?

    public init(guid: GUID, name: String, buildSettings: [String: BuildSetting], baseConfigurationFileReference: GUID? = nil) {
      self.guid = guid
      self.name = name
      self.buildSettings = buildSettings
      self.baseConfigurationFileReference = baseConfigurationFileReference
    }
  }

  // MARK: Targets

  public struct Target: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
      /// A native target producing a product of the given type.
      case standard(productType: String, productReference: ProductReference?)
      /// A target that only has dependencies and script phases.
      case aggregate
      /// A legacy ("external build system") target that runs a tool.
      case external(toolPath: String, arguments: String, workingDirectory: String, passBuildSettingsInEnvironment: Bool)
    }

    public struct ProductReference: Sendable, Hashable {
      public var guid: GUID
      public var name: String
      public init(guid: GUID, name: String) {
        self.guid = guid
        self.name = name
      }
    }

    public struct Dependency: Sendable, Hashable {
      public var target: GUID
      public var platformFilters: [PlatformFilter]
      public init(target: GUID, platformFilters: [PlatformFilter] = []) {
        self.target = target
        self.platformFilters = platformFilters
      }
    }

    public var guid: GUID
    public var name: String
    public var kind: Kind
    public var buildConfigurations: [BuildConfiguration]
    public var buildPhases: [BuildPhase]
    public var buildRules: [BuildRule]
    public var dependencies: [Dependency]

    public init(
      guid: GUID, name: String, kind: Kind, buildConfigurations: [BuildConfiguration],
      buildPhases: [BuildPhase] = [], buildRules: [BuildRule] = [], dependencies: [Dependency] = []
    ) {
      self.guid = guid
      self.name = name
      self.kind = kind
      self.buildConfigurations = buildConfigurations
      self.buildPhases = buildPhases
      self.buildRules = buildRules
      self.dependencies = dependencies
    }
  }

  public struct PlatformFilter: Sendable, Hashable, Comparable {
    public var platform: String
    public var environment: String

    public init(platform: String, environment: String = "") {
      self.platform = platform
      self.environment = environment
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
      (lhs.platform, lhs.environment) < (rhs.platform, rhs.environment)
    }
  }

  // MARK: Build phases

  public struct BuildPhase: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
      case sources, headers, frameworks, resources, rez
      /// `destinationSubfolder` is `<absolute>`, `<builtProductsDir>` or a
      /// build setting reference such as `$(FRAMEWORKS_FOLDER_PATH)`.
      case copyFiles(destinationSubfolder: String, destinationSubpath: String)
      case shellScript(ShellScript)

      public var typeIdentifier: String {
        switch self {
          case .sources: "com.apple.buildphase.sources"
          case .headers: "com.apple.buildphase.headers"
          case .frameworks: "com.apple.buildphase.frameworks"
          case .resources: "com.apple.buildphase.resources"
          case .rez: "com.apple.buildphase.rez"
          case .copyFiles: "com.apple.buildphase.copy-files"
          case .shellScript: "com.apple.buildphase.shell-script"
        }
      }
    }

    public struct ShellScript: Sendable, Hashable {
      public var name: String
      public var shellPath: String
      public var scriptContents: String
      public var inputFilePaths: [String]
      public var inputFileListPaths: [String]
      public var outputFilePaths: [String]
      public var outputFileListPaths: [String]
      public var emitEnvironment: Bool
      public var alwaysOutOfDate: Bool
      /// A `.d` dependency file, if the script writes one.
      public var dependencyFile: String?
      public var originalObjectID: String

      public init(
        name: String, shellPath: String, scriptContents: String,
        inputFilePaths: [String] = [], inputFileListPaths: [String] = [],
        outputFilePaths: [String] = [], outputFileListPaths: [String] = [],
        emitEnvironment: Bool = false, alwaysOutOfDate: Bool = false,
        dependencyFile: String? = nil, originalObjectID: String
      ) {
        self.name = name
        self.shellPath = shellPath
        self.scriptContents = scriptContents
        self.inputFilePaths = inputFilePaths
        self.inputFileListPaths = inputFileListPaths
        self.outputFilePaths = outputFilePaths
        self.outputFileListPaths = outputFileListPaths
        self.emitEnvironment = emitEnvironment
        self.alwaysOutOfDate = alwaysOutOfDate
        self.dependencyFile = dependencyFile
        self.originalObjectID = originalObjectID
      }
    }

    public var guid: GUID
    public var kind: Kind
    public var buildFiles: [BuildFile]
    public var runOnlyForDeploymentPostprocessing: Bool

    public init(guid: GUID, kind: Kind, buildFiles: [BuildFile] = [], runOnlyForDeploymentPostprocessing: Bool = false) {
      self.guid = guid
      self.kind = kind
      self.buildFiles = buildFiles
      self.runOnlyForDeploymentPostprocessing = runOnlyForDeploymentPostprocessing
    }
  }

  public struct BuildFile: Sendable, Hashable {
    public enum Reference: Sendable, Hashable {
      /// A file reference in the group tree.
      case file(GUID)
      /// The product of a target (anywhere in the workspace).
      case targetProduct(GUID)
    }

    public enum HeaderVisibility: String, Sendable, Hashable {
      case `public`, `private`
    }

    public var guid: GUID
    public var reference: Reference
    public var headerVisibility: HeaderVisibility?
    public var additionalCompilerOptions: String?
    public var codeSignOnCopy: Bool
    public var removeHeadersOnCopy: Bool
    public var shouldLinkWeakly: Bool
    public var platformFilters: [PlatformFilter]

    public init(
      guid: GUID, reference: Reference, headerVisibility: HeaderVisibility? = nil,
      additionalCompilerOptions: String? = nil, codeSignOnCopy: Bool = false,
      removeHeadersOnCopy: Bool = false, shouldLinkWeakly: Bool = false,
      platformFilters: [PlatformFilter] = []
    ) {
      self.guid = guid
      self.reference = reference
      self.headerVisibility = headerVisibility
      self.additionalCompilerOptions = additionalCompilerOptions
      self.codeSignOnCopy = codeSignOnCopy
      self.removeHeadersOnCopy = removeHeadersOnCopy
      self.shouldLinkWeakly = shouldLinkWeakly
      self.platformFilters = platformFilters
    }
  }

  // MARK: Build rules

  public struct BuildRule: Sendable, Hashable {
    public enum Input: Sendable, Hashable {
      case fileType(String)
      case filePatterns(String)
    }

    public enum Action: Sendable, Hashable {
      /// Use the given compiler spec (e.g. `com.apple.compilers.llvm.clang.1_0`).
      case compiler(String)
      case script(
        contents: String, inputFilePaths: [String], inputFileListPaths: [String],
        outputFilePaths: [String], outputFileListPaths: [String],
        outputFilesCompilerFlags: [String], runOncePerArchitecture: Bool
      )
    }

    public var guid: GUID
    public var name: String
    public var input: Input
    public var action: Action

    public init(guid: GUID, name: String, input: Input, action: Action) {
      self.guid = guid
      self.name = name
      self.input = input
      self.action = action
    }
  }
}
