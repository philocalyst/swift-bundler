import ArgumentParser
import Foundation
import SwiftBuildClient
import XcodeProjBuild

/// Builds Xcode projects without Xcode: translates them to PIF and builds
/// them with swift-build. Flags follow xcodebuild's where they overlap.
@main
struct SwiftXcodebuild: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "swift-xcodebuild",
    abstract: "Build Xcode projects and workspaces with swift-build, without Xcode.",
    discussion: """
      Positional arguments are actions (build, install, clean; default build) and \
      build setting overrides of the form NAME=value, as with xcodebuild.

      swbuild is found via -swbuild, $SWBUILD, PATH or the Swift toolchain; failing \
      that, the swift-build release matching the toolchain is built once from source.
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

  @Option(name: .customLong("scheme", withSingleDash: true), help: "Build the targets of a shared scheme.")
  var scheme: String?

  @Option(name: .customLong("configuration", withSingleDash: true), help: "The build configuration.")
  var buildConfiguration: String?

  @Option(name: .customLong("sdk", withSingleDash: true), help: "The SDK (SDKROOT), e.g. macosx.")
  var sdk: String?

  @Option(name: .customLong("arch", withSingleDash: true), help: "An architecture to build (repeatable).")
  var architectures: [String] = []

  @Option(
    name: .customLong("derivedDataPath", withSingleDash: true),
    help: "Where to put products and intermediates (default: ./build).")
  var derivedDataPath: String?

  @Option(
    name: .customLong("productsPath", withSingleDash: true),
    help: "Also copy the selected targets' products into this directory.")
  var productsPath: String?

  @Option(name: .customLong("swbuild", withSingleDash: true), help: "The swift-build swbuild executable to use.")
  var swbuild: String?

  @Option(
    name: .customLong("swiftBuildRevision", withSingleDash: true),
    help: "swift-build revision to build if none is installed (default: the toolchain's release).")
  var swiftBuildRevision: String?

  @Flag(name: .customLong("noProvision", withSingleDash: true), help: "Never build swift-build from source.")
  var noProvision = false

  @Option(
    name: .customLong("metalSources", withSingleDash: true),
    help: """
      compile: build Metal shaders (needs Xcode's Metal toolchain); copy: copy the \
      .metal sources into the product's resources instead, for runtime compilation.
      """)
  var metalSources: XcodeProjTranslator.Options.MetalSources = .compile

  @Flag(
    name: .customLong("includeDocumentationCatalogs", withSingleDash: true),
    help: "Keep DocC catalogs in Compile Sources (needs docc, which ships with Xcode).")
  var includeDocumentationCatalogs = false

  @Option(
    name: .customLong("dumpPIF", withSingleDash: true),
    help: "Write the generated PIF to this path instead of building.")
  var dumpPIF: String?

  @Flag(name: .customLong("list", withSingleDash: true), help: "List targets, configurations and schemes.")
  var list = false

  @Flag(name: .customLong("json", withSingleDash: true), help: "Print the result (or -list) as JSON on stdout.")
  var json = false

  @Flag(name: .customLong("verbose", withSingleDash: true), help: "Print command lines and all task output.")
  var verbose = false

  @Argument(help: "Actions (build, install, clean) and NAME=value build setting overrides.")
  var arguments: [String] = []

  mutating func run() throws {
    let container = try resolveContainer()
    let (actions, overrides) = try parseArguments()

    if list || dumpPIF != nil {
      let translated = try XcodeProjTranslator.translate(containerAt: container, options: translationOptions)
      for diagnostic in translated.diagnostics {
        printError(diagnostic.description)
      }
      if let dumpPIF {
        try translated.workspace.pifJSON().serialized(pretty: true)
          .write(toFile: dumpPIF, atomically: true, encoding: .utf8)
      }
      if list { printListing(translated) }
      return
    }

    var options = XcodeBuild.Options(container: container, derivedDataPath: derivedData)
    options.targets =
      allTargets ? .all
      : !targets.isEmpty ? .named(targets)
      : scheme.map(XcodeBuild.TargetSelection.scheme) ?? .default
    options.configuration = buildConfiguration
    options.sdk = sdk
    options.architectures = architectures
    options.overrides = overrides
    options.swbuild = swbuild.map { URL(fileURLWithPath: $0) }
    options.allowProvisioning = !noProvision
    options.swiftBuildRevision = swiftBuildRevision
    options.verbose = verbose
    options.translation = translationOptions

    var reports: [JSON] = []
    for action in actions {
      guard let buildAction = BuildRequest.Action(rawValue: action), action != "clean" else {
        // Only remove what builds create, in case -derivedDataPath points
        // somewhere shared.
        for item in ["Build", "swift-xcodebuild"] {
          try? FileManager.default.removeItem(at: derivedData.appendingPathComponent(item))
        }
        log("Cleaned \(derivedData.path)")
        continue
      }
      options.action = buildAction
      let result = try XcodeBuild.run(options, log: { [json] line in
        if json { printError(line) } else { print(line) }
      })
      reports.append(try report(result, action: action))
    }
    if json {
      // One document for the whole invocation, even with several actions.
      print(JSON.array(reports).serialized(pretty: true))
    }
  }

  var translationOptions: XcodeProjTranslator.Options {
    XcodeProjTranslator.Options(
      metalSources: metalSources,
      includeDocumentationCatalogs: includeDocumentationCatalogs
    )
  }

  var derivedData: URL {
    URL(fileURLWithPath: derivedDataPath ?? "build").standardizedFileURL
  }

  private func log(_ line: String) {
    if json { printError(line) } else { print(line) }
  }

  /// Like xcodebuild: an explicit container, else the only one in the
  /// current directory (workspaces win over projects).
  func resolveContainer() throws -> URL {
    if let workspace { return URL(fileURLWithPath: workspace) }
    if let project { return URL(fileURLWithPath: project) }
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: ".")) ?? []
    for pathExtension in ["xcworkspace", "xcodeproj"] {
      let matches = entries.filter { ($0 as NSString).pathExtension == pathExtension }
      if matches.count == 1 { return URL(fileURLWithPath: matches[0]) }
      if matches.count > 1 {
        throw ValidationError("Multiple .\(pathExtension)s in the current directory; pass -\(pathExtension == "xcodeproj" ? "project" : "workspace")")
      }
    }
    throw ValidationError("No .xcodeproj or .xcworkspace in the current directory; pass -project or -workspace")
  }

  func parseArguments() throws -> (actions: [String], overrides: [String: String]) {
    var actions: [String] = []
    var overrides: [String: String] = [:]
    for argument in arguments {
      if let equals = argument.firstIndex(of: "=") {
        overrides[String(argument[..<equals])] = String(argument[argument.index(after: equals)...])
      } else if argument == "clean" || BuildRequest.Action(rawValue: argument) != nil {
        actions.append(argument)
      } else {
        throw ValidationError("Unknown action '\(argument)'")
      }
    }
    return (actions.isEmpty ? ["build"] : actions, overrides)
  }

  /// Copies products if asked, prints them (unless printing JSON), and
  /// returns the action's JSON report.
  func report(_ result: XcodeBuild.BuildResult, action: String) throws -> JSON {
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
    let products: [JSON] = result.products.enumerated().map { index, product in
      var object: [String: JSON] = [
        "target": .string(product.target),
        "path": .string(product.location.path),
      ]
      if let type = product.productType { object["productType"] = .string(type) }
      if index < copied.count { object["copiedTo"] = .string(copied[index].path) }
      return .object(object)
    }
    return [
      "action": .string(action),
      "configuration": .string(result.configuration),
      "products": .array(products),
    ]
  }

  func printListing(_ translated: TranslatedWorkspace) {
    if json {
      let projects: [JSON] = translated.projects.map { project in
        [
          "name": .string(project.name),
          "path": .string(project.path.path),
          "configurations": .array(project.configurations.map(JSON.string)),
          "defaultConfiguration": .string(project.defaultConfiguration),
          "targets": .array(project.targets.map { target in
            var object: [String: JSON] = ["name": .string(target.name)]
            if let type = target.productType { object["productType"] = .string(type) }
            if let product = target.productFileName { object["product"] = .string(product) }
            return .object(object)
          }),
          "schemes": .array(project.schemes.map { .string($0.name) }),
        ]
      }
      print(JSON.array(projects).serialized(pretty: true))
      return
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
      print("\n    If no build configuration is specified \"\(project.defaultConfiguration)\" is used.")
      if !project.schemes.isEmpty {
        print("\n    Schemes:")
        for scheme in project.schemes { print("        \(scheme.name)") }
      }
      print("")
    }
  }
}

extension XcodeProjTranslator.Options.MetalSources: ExpressibleByArgument {}

func printError(_ line: String) {
  FileHandle.standardError.write(Data((line + "\n").utf8))
}
