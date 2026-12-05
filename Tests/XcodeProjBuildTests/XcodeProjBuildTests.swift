import Foundation
import Testing

@testable import SwiftBuildClient
@testable import XcodeProjBuild

/// The fixture exercises the translation end to end: a framework with
/// public/private headers and localised resources, linking a static library
/// by product reference; a tool whose sources mostly come from an Xcode 16
/// synchronised folder (with an excluded file that would fail to compile); a
/// script phase; and a project-level xcconfig.
let sampleProject = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/Sample/Sample.xcodeproj")

private func translateSample() throws -> TranslatedWorkspace {
  try XcodeProjTranslator.translate(containerAt: sampleProject)
}

private func target(_ name: String, in workspace: TranslatedWorkspace) throws -> PIF.Target {
  try #require(workspace.workspace.projects.flatMap(\.targets).first { $0.name == name })
}

private func phase(_ kind: PIF.BuildPhase.Kind, of target: PIF.Target) throws -> PIF.BuildPhase {
  try #require(target.buildPhases.first { $0.kind == kind })
}

/// Every file reference in a group tree, by GUID, with its path relative to
/// the tree's root.
private func files(in reference: PIF.Reference, prefix: String = "") -> [PIF.GUID: (path: String, file: PIF.FileReference)] {
  switch reference {
    case .file(let file):
      return [file.guid: (prefix + file.path, file)]
    case .group(let group), .variantGroup(let group), .versionGroup(let group):
      let base = group.path.isEmpty ? prefix : prefix + group.path + "/"
      return group.children.reduce(into: [:]) { result, child in
        result.merge(files(in: child, prefix: base)) { first, _ in first }
      }
  }
}

/// Collects log lines from `@Sendable` callbacks.
final class LockedLines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  var value: [String] { lock.withLock { lines } }
  func append(_ line: String) { lock.withLock { lines.append(line) } }
}

@Suite struct TranslationTests {
  @Test func summarisesProject() throws {
    let translated = try translateSample()
    let project = try #require(translated.projects.first)
    #expect(project.name == "Sample")
    #expect(project.configurations == ["Debug", "Release"])
    #expect(project.defaultConfiguration == "Release")
    #expect(project.targets.map(\.name) == ["Greeter", "Utilities", "hello"])
    #expect(project.targets.map(\.productFileName) == ["Greeter.framework", "libUtilities.a", "hello"])
    #expect(project.schemes.map(\.name) == ["Everything"])
    #expect(translated.diagnostics.isEmpty, "\(translated.diagnostics)")
  }

  @Test func resolvesSchemesAndDefaults() throws {
    let translated = try translateSample()
    #expect(try XcodeBuild.select(.scheme("Everything"), in: translated).map(\.name) == ["Greeter", "hello"])
    // Every target doubles as an implicit scheme, as in Xcode.
    #expect(try XcodeBuild.select(.scheme("Utilities"), in: translated).map(\.name) == ["Utilities"])
    #expect(try XcodeBuild.select(.default, in: translated).map(\.name) == ["Greeter"])
    #expect(throws: XcodeBuild.Error.self) { try XcodeBuild.select(.named(["Nope"]), in: translated) }
  }

  @Test func translatesHeadersSourcesAndAttributes() throws {
    let greeter = try target("Greeter", in: translateSample())
    guard case .standard(let productType, let product) = greeter.kind else {
      Issue.record("Greeter should be a standard target")
      return
    }
    #expect(productType == "com.apple.product-type.framework")
    #expect(product?.name == "Greeter.framework")

    let headers = try phase(.headers, of: greeter).buildFiles
    #expect(headers.map(\.headerVisibility) == [.public, .private])

    let sources = try phase(.sources, of: greeter).buildFiles
    #expect(sources.map(\.additionalCompilerOptions) == ["-DGREETER_FILE_FLAG=1"])
  }

  @Test func omitsDocumentationCatalogsUnlessAsked() throws {
    // Greeter.docc is in Greeter's Compile Sources (as in Syphon); swift-build
    // fails looking for docc when a target has one, so it's left out.
    let byDefault = try target("Greeter", in: translateSample())
    #expect(try phase(.sources, of: byDefault).buildFiles.count == 1)

    let options = XcodeProjTranslator.Options(includeDocumentationCatalogs: true)
    let withCatalogs = try target("Greeter", in: XcodeProjTranslator.translate(containerAt: sampleProject, options: options))
    #expect(try phase(.sources, of: withCatalogs).buildFiles.count == 2)
  }

  @Test func linksProductsByTargetReference() throws {
    let translated = try translateSample()
    let greeter = try target("Greeter", in: translated)
    let utilities = try target("Utilities", in: translated)
    let linked = try phase(.frameworks, of: greeter).buildFiles
    // Products must be referenced through their target, never as files.
    #expect(linked.map(\.reference) == [.targetProduct(utilities.guid)])
    #expect(greeter.dependencies.map(\.target) == [utilities.guid])
  }

  @Test func keepsProductsOutOfTheGroupTree() throws {
    let project = try #require(try translateSample().workspace.projects.first)
    let paths = files(in: .group(project.groupTree)).values.map(\.path)
    #expect(!paths.contains("Greeter.framework"))
    #expect(!paths.contains("libUtilities.a"))
    #expect(paths.contains("Greeter/Greeter.m"))
  }

  @Test func translatesVariantGroups() throws {
    let translated = try translateSample()
    let project = try #require(translated.workspace.projects.first)
    let localisation = try #require(files(in: .group(project.groupTree)).values.first { $0.path.hasSuffix("Greeting.strings") })
    #expect(localisation.path == "Greeter/en.lproj/Greeting.strings")
    #expect(localisation.file.regionVariantName == "en")

    let resources = try phase(.resources, of: try target("Greeter", in: translated)).buildFiles
    #expect(resources.count == 1)
  }

  @Test func linksBaseConfigurationsToTheGroupTree() throws {
    let project = try #require(try translateSample().workspace.projects.first)
    let treeFiles = files(in: .group(project.groupTree))
    for configuration in project.buildConfigurations {
      let reference = try #require(configuration.baseConfigurationFileReference)
      #expect(treeFiles[reference]?.path == "Shared.xcconfig")
    }
  }

  @Test func expandsSynchronizedFolders() throws {
    let translated = try translateSample()
    let project = try #require(translated.workspace.projects.first)
    let treeFiles = files(in: .group(project.groupTree))
    let hello = try target("hello", in: translated)

    let sources = try phase(.sources, of: hello).buildFiles.compactMap { file -> String? in
      guard case .file(let guid) = file.reference else { return nil }
      return treeFiles[guid]?.path
    }
    // main.c is listed explicitly; the rest come from the synchronised
    // folder, minus the membership exception, in nested folders too.
    #expect(sources.sorted() == ["Synced/Nested/nested.c", "Synced/answer.c", "main.c"])
    // Tools have no resources, so the Markdown file isn't copied.
    #expect(!hello.buildPhases.contains { $0.kind == .resources })
  }

  @Test func guidsAreUniqueAcrossTheTreeAndProducts() throws {
    let project = try #require(try translateSample().workspace.projects.first)
    var guids: [PIF.GUID] = []
    func collect(_ reference: PIF.Reference) {
      guids.append(reference.guid)
      switch reference {
        case .group(let group), .variantGroup(let group), .versionGroup(let group):
          group.children.forEach(collect)
        case .file:
          break
      }
    }
    collect(.group(project.groupTree))
    for target in project.targets {
      if case .standard(_, let product?) = target.kind { guids.append(product.guid) }
    }
    #expect(Set(guids).count == guids.count)
  }
}

@Suite struct SerializationTests {
  @Test func followsTheLoaderRules() throws {
    let pif = try translateSample().workspace.pifJSON()
    guard case .array(let objects) = pif else {
      Issue.record("PIF must be an array")
      return
    }
    // The workspace comes first; everything links up by signature.
    guard case .object(let workspace) = objects[0] else { return }
    #expect(workspace["type"] == "workspace")
    let signatures = Set(objects.compactMap { object -> String? in
      guard case .object(let members) = object, case .string(let signature) = members["signature"] else { return nil }
      return signature
    })
    #expect(signatures.count == objects.count)
    #expect(signatures.allSatisfy { $0.contains("@v12_") })

    // No JSON booleans anywhere in a PIF (the loader only accepts "true"/"false").
    func checkNoBooleans(_ value: JSON) {
      switch value {
        case .bool: Issue.record("Found a JSON boolean in the PIF")
        case .array(let values): values.forEach(checkNoBooleans)
        case .object(let members):
          members.values.forEach(checkNoBooleans)
          // Groups and variant groups must have names; `data` is reserved.
          if members["type"] == "group" || members["type"] == "variantGroup" {
            #expect(members["name"] != nil)
          }
          #expect(members["data"] == nil)
        default: break
      }
    }
    checkNoBooleans(pif)
  }

  @Test func signaturesAreDeterministic() throws {
    let first = try translateSample().workspace.pifJSON().serialized()
    let second = try translateSample().workspace.pifJSON().serialized()
    #expect(first == second)
  }

  @Test func escapesStrings() {
    #expect(JSON.string("a\"b\\c\nd\u{1}").serialized() == #""a\"b\\c\nd\u0001""#)
  }

  @Test func buildRequestHasEveryRequiredKey() {
    let request = BuildRequest(
      configuration: "Release", targets: ["T"], overrides: ["A": "B"],
      derivedDataPath: URL(fileURLWithPath: "/tmp/dd"))
    guard case .object(let json) = request.json, case .object(let parameters)? = json["parameters"] else {
      Issue.record("Request must be an object")
      return
    }
    let required = [
      "parameters", "configuredTargets", "useParallelTargets", "useImplicitDependencies", "dependencyScope",
      "useDryRun", "continueBuildingAfterErrors", "hideShellScriptEnvironment", "showNonLoggedProgress",
      "buildCommand", "enableIndexBuildArena", "useLegacyBuildLocations",
    ]
    for key in required { #expect(json[key] != nil, "missing \(key)") }
    #expect(parameters["action"] == "build")
    #expect(parameters["overrides"] == ["commandLine": ["table": ["A": "B"]], "synthesized": ["table": [:]]])
  }
}

@Suite struct ClientTests {
  @Test func decodesFramedEventsAcrossChunks() {
    var decoder = FrameDecoder()
    let event = #"{"kind":"buildCompleted","result":"ok"}"#
    let stream = "\(event.utf8.count)\n\(event)\nerror: plain text\n"
    var items: [FrameDecoder.Item] = []
    // Feed it a byte at a time to exercise frames split across reads.
    for byte in stream.utf8 {
      items += decoder.push(Data([byte]))
    }
    items += decoder.finish()
    #expect(items.count == 2)
    if case .event(let object) = items.first {
      #expect(object["result"] as? String == "ok")
    } else {
      Issue.record("Expected an event first")
    }
    if case .text(let text) = items.last {
      #expect(text == "error: plain text")
    } else {
      Issue.record("Expected trailing text")
    }
  }

  @Test func rendersEachDiagnosticOnce() {
    let lines = LockedLines()
    let renderer = EventRenderer(verbose: false, log: lines.append)
    // swbuild follows each structured diagnostic with a legacy copy.
    renderer.handle(.event(["kind": "error", "message": "docc is not absolute"]))
    renderer.handle(.event(["kind": "buildDiagnostic", "message": "docc is not absolute"]))
    renderer.handle(.event(["kind": "targetDiagnostic", "message": "only in the legacy stream"]))
    #expect(lines.value == ["error: docc is not absolute", "only in the legacy stream"])
    #expect(renderer.errors == ["error: docc is not absolute"])
    #expect(renderer.unmatchedLegacyMessages == ["only in the legacy stream"])
  }

  @Test func disablesStepsWhoseXcodeToolsAreMissing() {
    let noVerifier = { (tool: String) in tool != "modules-verifier" }
    let (overrides, notes) = ToolFallback.overrides(adding: [:], isAvailable: noVerifier, isAppleClang: { true })
    #expect(overrides == ["ENABLE_MODULE_VERIFIER": "NO"])
    #expect(notes.count == 1)

    // Explicit settings always win; each tool is probed once.
    var probed: [String] = []
    let explicit = ToolFallback.overrides(
      adding: ["ENABLE_MODULE_VERIFIER": "YES"], isAvailable: { probed.append($0); return false }, isAppleClang: { true })
    #expect(
      explicit.overrides == [
        "ENABLE_MODULE_VERIFIER": "YES", "SDK_STAT_CACHE_ENABLE": "NO",
        "GENERATE_TEXT_BASED_STUBS": "NO", "GENERATE_INTERMEDIATE_TEXT_BASED_STUBS": "NO",
      ])
    #expect(probed == ["clang-stat-cache", "tapi"])
  }

  @Test func avoidsPrecompiledPrefixHeadersWithUpstreamClang() {
    // Nix's clang is upstream LLVM's.
    let upstream = ToolFallback.overrides(adding: [:], isAvailable: { _ in true }, isAppleClang: { false })
    #expect(upstream.overrides == ["GCC_PRECOMPILE_PREFIX_HEADER": "NO"])

    var probes = 0
    let apple = ToolFallback.overrides(
      adding: [:], isAvailable: { _ in true }, isAppleClang: { probes += 1; return true })
    #expect(apple.overrides.isEmpty)
    #expect(probes == 1)
  }

  @Test func parsesToolchainVersions() {
    #expect(SwiftBuildProvisioner.parseSwiftVersion("Apple Swift version 6.1.2 (swiftlang-6.1.2.1.2 clang-1700.0.13.5)") == "6.1.2")
    #expect(SwiftBuildProvisioner.parseSwiftVersion("Swift version 6.2 (swift-6.2-RELEASE)") == "6.2")
    #expect(SwiftBuildProvisioner.parseSwiftVersion("nonsense") == nil)
  }

  @Test func prefersExplicitAndEnvironmentInstallations() {
    let explicit = URL(fileURLWithPath: "/explicit/swbuild")
    #expect(SwiftBuildInstallation.locate(explicit: explicit, environment: [:])?.origin == .explicit)
    let fromEnvironment = SwiftBuildInstallation.locate(environment: ["SWBUILD": "/env/swbuild"])
    #expect(fromEnvironment?.installation.swbuild.path == "/env/swbuild")
  }
}

/// Builds the fixture for real when a swift-build installation is available
/// (e.g. `SWBUILD=$(which swbuild) swift test`).
@Suite struct EndToEndTests {
  static var swbuild: SwiftBuildInstallation? {
    SwiftBuildInstallation.locate()?.installation
  }

  @Test(.enabled(if: swbuild != nil, "needs swift-build's swbuild (set $SWBUILD)"))
  func buildsTheSampleProject() throws {
    let derivedData = FileManager.default.temporaryDirectory
      .appendingPathComponent("XcodeProjBuildTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: derivedData) }

    var options = XcodeBuild.Options(container: sampleProject, derivedDataPath: derivedData)
    options.targets = .scheme("Everything")
    options.overrides["CODE_SIGNING_ALLOWED"] = "NO"
    options.allowProvisioning = false
    let result = try XcodeBuild.run(options) { print($0) }

    #expect(result.products.map(\.target) == ["Greeter", "hello"])
    let framework = try #require(result.products.first { $0.target == "Greeter" }).location
    // A real versioned framework bundle, headers in place.
    #expect(FileManager.default.fileExists(atPath: framework.appendingPathComponent("Versions/A/Greeter").path))
    #expect(FileManager.default.fileExists(atPath: framework.appendingPathComponent("Headers/Greeter.h").path))
    #expect(FileManager.default.fileExists(atPath: framework.appendingPathComponent("PrivateHeaders/GreeterPrivate.h").path))
    #expect(FileManager.default.fileExists(atPath: framework.appendingPathComponent("Resources/en.lproj/Greeting.strings").path))

    // The tool links the static library and only the non-excluded synced sources.
    let hello = try #require(result.products.first { $0.target == "hello" }).location
    #expect(try Subprocess.output(hello.path, []) == "42!")
  }
}
