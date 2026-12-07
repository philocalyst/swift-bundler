import ArgumentParser
import Foundation
import SwiftBuildPIF
import XcodeProjBuild

/// Builds Xcode projects without Xcode: translates them to PIF and builds
/// them with swift-build. Flags follow xcodebuild's where they overlap.
@main
struct SwiftXcodebuild: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "swift-xcodebuild",
    abstract: "Build Xcode projects and workspaces with swift-build, without Xcode.",
    discussion: """
      Positional arguments are actions (build, install, installhdrs, installapi, \
      analyze, clean; default build) and build setting overrides of the form \
      NAME=value, as with xcodebuild.

      swift-build runs inside this process, with the toolchain whose swiftc comes \
      first on PATH (or Xcode's, when that's a Command Line Tools or Xcode swiftc).
      """
  )

  @Option(name: .customLong("project", withSingleDash: true), help: "The .xcodeproj to build.")
  var project: String?

  @Option(name: .customLong("workspace", withSingleDash: true), help: "The .xcworkspace to build.")
  var workspace: String?

  @Option(name: .customLong("target", withSingleDash: true), help: "A target to build (repeatable).")
  var targets: [String] = []

  @Flag(name: .customLong("alltargets", withSingleDash: true), help: "Build every target.")
  var allTargets = false

  @Option(
    name: .customLong("scheme", withSingleDash: true),
    help: "Build the targets of a shared scheme."
  )
  var scheme: String?

  @Option(name: .customLong("configuration", withSingleDash: true), help: "The build configuration.")
  var buildConfiguration: String?

  @Option(name: .customLong("sdk", withSingleDash: true), help: "The SDK (SDKROOT), e.g. macosx.")
  var sdk: String?

  @Option(
    name: .customLong("arch", withSingleDash: true),
    help: "An architecture to build (repeatable)."
  )
  var architectures: [String] = []

  @Option(
    name: .customLong("destination", withSingleDash: true),
    help: """
      The platform to build for, as with xcodebuild: generic/platform=NAME \
      (e.g. macOS or iOS Simulator), optionally with variant=Mac Catalyst.
      """
  )
  var destination: String?

  @Option(
    name: .customLong("derivedDataPath", withSingleDash: true),
    help: """
      Where to put products and intermediates. Without it, they go where the \
      projects' SYMROOT and OBJROOT say (build next to each project), as with \
      xcodebuild, and swift-build's own state goes in ./build.
      """
  )
  var derivedDataPath: String?

  @Option(name: .customLong("jobs", withSingleDash: true), help: "How many tasks to run at once.")
  var jobs: Int?

  @Option(
    name: .customLong("productsPath", withSingleDash: true),
    help: "Also copy the selected targets' products into this directory."
  )
  var productsPath: String?

  // xcodebuild flags that CMake passes, for what swift-xcodebuild always
  // does: build targets in parallel and leave script environments out of
  // the log.
  @Flag(name: .customLong("parallelizeTargets", withSingleDash: true), help: .hidden)
  var parallelizeTargets = false
  @Flag(name: .customLong("hideShellScriptEnvironment", withSingleDash: true), help: .hidden)
  var hideShellScriptEnvironment = false

  @Option(
    name: .customLong("metalSources", withSingleDash: true),
    help: """
      compile: build Metal shaders (needs Xcode's Metal toolchain); copy: copy the \
      .metal sources into the product's resources instead, for runtime compilation.
      """
  )
  var metalSources: XcodeProjTranslator.Options.MetalSources = .compile

  @Flag(
    name: .customLong("includeDocumentationCatalogs", withSingleDash: true),
    help: "Keep DocC catalogs in Compile Sources (needs docc, which ships with Xcode)."
  )
  var includeDocumentationCatalogs = false

  @Option(
    name: .customLong("dumpPIF", withSingleDash: true),
    help: "Write the generated PIF to this path instead of building."
  )
  var dumpPIF: String?

  @Flag(
    name: .customLong("list", withSingleDash: true),
    help: "List targets, configurations and schemes."
  )
  var list = false

  @Flag(
    name: .customLong("json", withSingleDash: true),
    help: "Print the result (or -list) as JSON on stdout."
  )
  var json = false

  @Flag(
    name: .customLong("verbose", withSingleDash: true),
    help: "Print command lines and all task output."
  )
  var verbose = false

  @Argument(help: "Actions (build, install, clean) and NAME=value build setting overrides.")
  var arguments: [String] = []

  mutating func run() async throws {
    let container = try resolveContainer()
    let (actions, overrides) = try parseArguments()

    if list || dumpPIF != nil {
      let translated = try XcodeBuild.translate(container, options: translationOptions)
      for diagnostic in translated.diagnostics {
        printError(diagnostic.description)
      }
      if let dumpPIF {
        try write(translated.workspace, to: URL(fileURLWithPath: dumpPIF))
      }
      if list { try printListing(translated) }
      return
    }

    let platform = try destination.map(Self.parseDestination)
    var options = XcodeBuild.Options(container: container, derivedDataPath: derivedData)
    options.buildLocations = derivedDataPath == nil ? .projectSettings : .derivedData
    options.jobs = jobs
    options.targets =
      allTargets ? .all
      : !targets.isEmpty ? .named(targets)
      : scheme.map(XcodeBuild.TargetSelection.scheme) ?? .default
    options.configuration = buildConfiguration
    options.sdk = sdk ?? platform?.sdk
    options.sdkVariant = platform?.variant
    options.architectures = architectures
    options.overrides = overrides
    options.verbose = verbose
    options.translation = translationOptions

    var reports: [ActionReport] = []
    for action in actions {
      guard let action else {
        // Only remove what builds create, in case -derivedDataPath points
        // somewhere shared.
        for item in ["Build", "swift-xcodebuild"] {
          try? FileManager.default.removeItem(at: derivedData.appendingPathComponent(item))
        }
        log("Cleaned \(derivedData.path)")
        continue
      }
      options.action = action
      let result = try await XcodeBuild.run(options) { [json] line in
        if json { printError(line) } else { print(line) }
      }
      reports.append(try report(result, action: action))
    }
    if json {
      // One document for the whole invocation, even with several actions.
      try printJSON(reports)
    }
  }

  var translationOptions: XcodeProjTranslator.Options {
    XcodeProjTranslator.Options(
      metalSources: metalSources,
      includeDocumentationCatalogs: includeDocumentationCatalogs
    )
  }

  /// The SDK (and SDK variant) of a `-destination` naming a generic platform,
  /// the only kind there is without Xcode's devices and simulators.
  static func parseDestination(
    _ destination: String
  ) throws(ValidationError) -> (sdk: String, variant: String?) {
    var fields: [String: String] = [:]
    for field in destination.split(separator: "," as Character) {
      guard let equals = field.firstIndex(of: "=") else {
        throw ValidationError("Invalid -destination field '\(field)'; expected KEY=VALUE")
      }
      let key = field[..<equals].trimmingCharacters(in: .whitespaces)
      fields[key] = field[field.index(after: equals)...].trimmingCharacters(in: .whitespaces)
    }
    guard let platform = fields["generic/platform"] ?? fields["platform"],
      let sdk = destinationSDKs[platform]
    else {
      throw ValidationError(
        "Unsupported -destination '\(destination)'; use generic/platform=NAME, where NAME is one of "
          + destinationSDKs.keys.sorted().joined(separator: ", ")
      )
    }
    switch fields["variant"] {
      case nil: return (sdk, nil)
      case "Mac Catalyst" where sdk == "macosx": return (sdk, "iosmac")
      case let variant?:
        throw ValidationError("Unsupported -destination variant '\(variant)'")
    }
  }

  static let destinationSDKs = [
    "macOS": "macosx",
    "iOS": "iphoneos", "iOS Simulator": "iphonesimulator",
    "tvOS": "appletvos", "tvOS Simulator": "appletvsimulator",
    "watchOS": "watchos", "watchOS Simulator": "watchsimulator",
    "visionOS": "xros", "visionOS Simulator": "xrsimulator",
    "DriverKit": "driverkit",
  ]

  var derivedData: URL {
    URL(fileURLWithPath: derivedDataPath ?? "build").standardizedFileURL
  }

  private func log(_ line: String) {
    if json { printError(line) } else { print(line) }
  }

  /// Like xcodebuild: an explicit container, else the only one in the
  /// current directory (workspaces win over projects).
  func resolveContainer() throws(ValidationError) -> URL {
    if let workspace { return URL(fileURLWithPath: workspace) }
    if let project { return URL(fileURLWithPath: project) }
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: ".")) ?? []
    for pathExtension in ["xcworkspace", "xcodeproj"] {
      let matches = entries.filter { ($0 as NSString).pathExtension == pathExtension }
      if matches.count == 1 { return URL(fileURLWithPath: matches[0]) }
      if matches.count > 1 {
        throw ValidationError(
          "Multiple .\(pathExtension)s in the current directory; pass -\(pathExtension == "xcodeproj" ? "project" : "workspace")"
        )
      }
    }
    throw ValidationError(
      "No .xcodeproj or .xcworkspace in the current directory; pass -project or -workspace"
    )
  }

  /// Actions in order (`nil` for `clean`) and setting overrides.
  func parseArguments() throws(ValidationError) -> (
    actions: [XcodeBuild.Action?], overrides: [String: String]
  ) {
    var actions: [XcodeBuild.Action?] = []
    var overrides: [String: String] = [:]
    for argument in arguments {
      if let equals = argument.firstIndex(of: "=") {
        overrides[String(argument[..<equals])] = String(argument[argument.index(after: equals)...])
      } else if argument == "clean" {
        actions.append(nil)
      } else if let action = XcodeBuild.Action(rawValue: argument) {
        actions.append(action)
      } else if argument == "docbuild" {
        throw ValidationError(
          "The docbuild action isn't supported: it needs DocC, which ships with Xcode"
        )
      } else {
        throw ValidationError("Unknown action '\(argument)'")
      }
    }
    return (actions.isEmpty ? [.build] : actions, overrides)
  }

  struct ActionReport: Encodable {
    struct Product: Encodable {
      var target: String
      var path: String
      var productType: String?
      var copiedTo: String?
    }

    var action: String
    var configuration: String
    var products: [Product]
  }

  /// Copies products if asked, prints them (unless printing JSON), and
  /// returns the action's report.
  func report(_ result: XcodeBuild.BuildResult, action: XcodeBuild.Action) throws(XcodeBuild.Error) -> ActionReport {
    var copied: [URL] = []
    if let productsPath {
      copied = try XcodeBuild.copy(result.products, to: URL(fileURLWithPath: productsPath))
    }
    if !json {
      for (index, product) in result.products.enumerated() {
        let destination = index < copied.count ? " -> \(copied[index].path)" : ""
        print("\(product.target): \(product.location.path)\(destination)")
      }
    }
    let products = result.products.enumerated().map { index, product in
      ActionReport.Product(
        target: product.target,
        path: product.location.path,
        productType: product.productType,
        copiedTo: index < copied.count ? copied[index].path : nil
      )
    }
    return ActionReport(
      action: action.rawValue,
      configuration: result.configuration,
      products: products
    )
  }

  struct ProjectListing: Encodable {
    struct Target: Encodable {
      var name: String
      var productType: String?
      var product: String?
    }

    var name: String
    var path: String
    var configurations: [String]
    var defaultConfiguration: String
    var targets: [Target]
    var schemes: [String]
  }

  func printListing(_ translated: TranslatedWorkspace) throws(CommandError) {
    if json {
      try printJSON(translated.projects.map { project in
        ProjectListing(
          name: project.name,
          path: project.path.path,
          configurations: project.configurations,
          defaultConfiguration: project.defaultConfiguration,
          targets: project.targets.map { target in
            ProjectListing.Target(
              name: target.name,
              productType: target.productType,
              product: target.productFileName
            )
          },
          schemes: project.schemes.map(\.name)
        )
      })
      return
    }
    if !translated.workspaceSchemes.isEmpty {
      print("Information about workspace \"\(translated.workspace.name)\":")
      print("    Schemes:")
      for scheme in translated.workspaceSchemes { print("        \(scheme.name)") }
      print("")
    }
    for project in translated.projects {
      print("Information about project \"\(project.name)\":")
      print("    Targets:")
      for target in project.targets {
        let product = target.productFileName.map { " (\($0))" } ?? ""
        print("        \(target.name)\(product)")
      }
      print("\n    Build Configurations:")
      for configuration in project.configurations { print("        \(configuration)") }
      print(
        "\n    If no build configuration is specified \"\(project.defaultConfiguration)\" is used."
      )
      if !project.schemes.isEmpty {
        print("\n    Schemes:")
        for scheme in project.schemes { print("        \(scheme.name)") }
      }
      print("")
    }
  }
}

extension XcodeProjTranslator.Options.MetalSources: ExpressibleByArgument {}

enum CommandError: Error, CustomStringConvertible {
  case failedToEncodePIF(PIF.EncodingError)
  case failedToWrite(URL, cause: any Error)
  case failedToEncodeJSON(cause: any Error)

  var description: String {
    switch self {
      case .failedToEncodePIF(let error):
        error.description
      case .failedToWrite(let file, let cause):
        "Failed to write '\(file.path)': \(cause)"
      case .failedToEncodeJSON(let cause):
        "Failed to encode JSON output: \(cause)"
    }
  }
}

extension SwiftXcodebuild {
  func write(_ workspace: PIF.Workspace, to file: URL) throws(CommandError) {
    let data: Data
    do throws(PIF.EncodingError) {
      data = try workspace.encodedPIF(prettyPrinted: true)
    } catch {
      throw .failedToEncodePIF(error)
    }
    do {
      try data.write(to: file, options: .atomic)
    } catch {
      throw .failedToWrite(file, cause: error)
    }
  }

  func printJSON(_ value: some Encodable) throws(CommandError) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    do {
      print(String(decoding: try encoder.encode(value), as: UTF8.self))
    } catch {
      throw .failedToEncodeJSON(cause: error)
    }
  }
}

func printError(_ line: String) {
  FileHandle.standardError.write(Data((line + "\n").utf8))
}
