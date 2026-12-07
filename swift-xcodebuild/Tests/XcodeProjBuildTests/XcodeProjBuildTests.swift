import Foundation
import Testing

@testable import SwiftBuildPIF
@testable import XcodeProjBuild

/// The fixture exercises the translation end to end: a framework with
/// public/private headers and localised resources, linking a static library
/// by product reference; a tool whose sources mostly come from an Xcode 16
/// synchronised folder (with an excluded file that would fail to compile); a
/// script phase; an Xcode 26 style Copy Files phase (`dstSubfolder`); and a
/// project-level xcconfig. The framework's product reference names the binary
/// inside it, as CMake's Xcode generator writes them. `Sample.xcworkspace` wraps the project and adds a
/// shared scheme of its own.
let sampleProject = Bundle.module.resourceURL!.appendingPathComponent(
  "Fixtures/Sample/Sample.xcodeproj"
)
let sampleWorkspace = Bundle.module.resourceURL!.appendingPathComponent(
  "Fixtures/Sample/Sample.xcworkspace"
)

func translateSample() throws -> TranslatedWorkspace {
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
private func files(in reference: PIF.Reference, prefix: String = "") -> [
  PIF.GUID: (path: String, file: PIF.FileReference)
] {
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

@Suite struct TranslationTests {
  /// pbxproj arrays are words joined by spaces, as Xcode reads them, so an
  /// element can hold several words (CMake's do) or one quoted word.
  @Test func joinsArraySettingsLikeXcode() {
    #expect(
      ProjectTranslator.buildSetting([#""$(SRCROOT)/A B""#, " -a -b", "$(inherited)"])
        == .string(#""$(SRCROOT)/A B"  -a -b $(inherited)"#)
    )
    #expect(ProjectTranslator.buildSetting("-a") == .string("-a"))
    #expect(ProjectTranslator.buildSetting(true) == .string("YES"))
  }

  @Test func summarisesProject() throws {
    let translated = try translateSample()
    let project = try #require(translated.projects.first)
    #expect(project.name == "Sample")
    #expect(project.configurations == ["Debug", "Release"])
    #expect(project.defaultConfiguration == "Release")
    #expect(project.targets.map(\.name) == ["Greeter", "Utilities", "hello"])
    #expect(
      project.targets.map(\.productFileName) == ["Greeter.framework", "libUtilities.a", "hello"]
    )
    #expect(project.schemes.map(\.name) == ["Everything"])
    #expect(translated.diagnostics.isEmpty, "\(translated.diagnostics)")
  }

  @Test func resolvesSchemesAndDefaults() throws {
    let translated = try translateSample()
    #expect(
      try XcodeBuild.select(.scheme("Everything"), in: translated).map(\.name) == [
        "Greeter",
        "hello"
      ]
    )
    // Every target doubles as an implicit scheme, as in Xcode.
    #expect(try XcodeBuild.select(.scheme("Utilities"), in: translated).map(\.name) == ["Utilities"])
    #expect(try XcodeBuild.select(.default, in: translated).map(\.name) == ["Greeter"])
    #expect(throws: XcodeBuild.Error.self) { try XcodeBuild.select(.named(["Nope"]), in: translated) }
  }

  @Test func loadsWorkspaceSchemes() throws {
    let translated = try XcodeProjTranslator.translate(containerAt: sampleWorkspace)
    #expect(translated.workspaceSchemes.map(\.name) == ["Tools"])
    // The workspace's schemes and its projects' schemes are all usable.
    #expect(translated.schemes.map(\.name) == ["Tools", "Everything"])
    #expect(try XcodeBuild.select(.scheme("Tools"), in: translated).map(\.name) == ["hello"])
    #expect(
      try XcodeBuild.select(.scheme("Everything"), in: translated).map(\.name) == [
        "Greeter",
        "hello"
      ]
    )
  }

  @Test func excludesTestBundlesFromEverythingButTests() throws {
    var translated = try translateSample()
    let unitTests = TranslatedWorkspace.TargetSummary(
      guid: "T1", name: "GreeterTests", productType: "com.apple.product-type.bundle.unit-test",
      productFileName: "GreeterTests.xctest", dependencies: []
    )
    let uiTests = TranslatedWorkspace.TargetSummary(
      guid: "T2", name: "GreeterUITests", productType: "com.apple.product-type.bundle.ui-testing",
      productFileName: "GreeterUITests.xctest", dependencies: []
    )
    translated.projects[0].targets += [unitTests, uiTests]
    #expect(try XcodeBuild.select(.all, in: translated).count == 5)
    #expect(
      try XcodeBuild.select(.allExceptTests, in: translated).map(\.name) == [
        "Greeter",
        "Utilities",
        "hello"
      ]
    )
  }

  @Test func readsXcode26CopyFilesDestinations() throws {
    let greeter = try target("Greeter", in: translateSample())
    let copy = try #require(greeter.buildPhases.first { phase in
      if case .copyFiles = phase.kind { return true }
      return false
    })
    // `dstSubfolder = Resources`, which the pinned XcodeProj doesn't read.
    #expect(
      copy.kind == .copyFiles(
        destinationSubfolder: "$(UNLOCALIZED_RESOURCES_FOLDER_PATH)",
        destinationSubpath: ""
      )
    )
    #expect(copy.buildFiles.count == 1)

    #expect(
      ProjectTranslator.destinationSubfolder(named: "Frameworks") == "$(FRAMEWORKS_FOLDER_PATH)"
    )
    #expect(ProjectTranslator.destinationSubfolder(named: "PlugIns") == "$(PLUGINS_FOLDER_PATH)")
    #expect(
      ProjectTranslator.destinationSubfolder(named: "ProductsDirectory") == "<builtProductsDir>"
    )
    #expect(ProjectTranslator.destinationSubfolder(named: "Nonsense") == nil)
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
    let withCatalogs = try target(
      "Greeter",
      in: XcodeProjTranslator.translate(containerAt: sampleProject, options: options)
    )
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
    let localisation = try #require(
      files(in: .group(project.groupTree)).values.first { $0.path.hasSuffix("Greeting.strings") }
    )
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

/// The encoded PIF, as plain JSON values for inspection.
private func pifObjects(_ workspace: PIF.Workspace) throws -> [[String: Any]] {
  let data = try workspace.encodedPIF()
  return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
}

@Suite struct SerializationTests {
  @Test func followsTheLoaderRules() throws {
    let objects = try pifObjects(translateSample().workspace)
    // The workspace comes first; everything links up by signature.
    #expect(
      objects.map { $0["type"] as? String } == ["workspace", "project", "target", "target", "target"]
    )
    let signatures = Set(objects.compactMap { $0["signature"] as? String })
    #expect(signatures.count == objects.count)
    #expect(signatures.allSatisfy { $0.contains("@v\(PIF.Workspace.schemaVersion)_") })
    let workspace = try #require(objects[0]["contents"] as? [String: Any])
    #expect(
      workspace["projects"] as? [String] == objects[1...1].compactMap { $0["signature"] as? String }
    )
    let project = try #require(objects[1]["contents"] as? [String: Any])
    #expect(
      project["targets"] as? [String] == objects[2...].compactMap { $0["signature"] as? String }
    )
    #expect(project["projectIsPackage"] as? String == "false")

    // No JSON booleans anywhere in a PIF (the loader only accepts "true"/"false").
    func check(_ value: Any) {
      switch value {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
          Issue.record("Found a JSON boolean in the PIF")
        case let values as [Any]:
          values.forEach(check)
        case let members as [String: Any]:
          members.values.forEach(check)
          // Groups and variant groups must have names; `data` is reserved.
          if members["type"] as? String == "group" || members["type"] as? String == "variantGroup" {
            #expect(members["name"] != nil)
          }
          #expect(members["data"] == nil)
        default:
          break
      }
    }
    check(objects)
  }

  @Test func encodesBuildFilesAndTargetReferences() throws {
    let objects = try pifObjects(translateSample().workspace)
    let targets = objects.compactMap { $0["contents"] as? [String: Any] }.filter { $0[
      "productTypeIdentifier"
    ] != nil }
    let greeter = try #require(targets.first { $0["name"] as? String == "Greeter" })
    #expect(greeter["approvedByUser"] as? String == "true")
    let phases = try #require(greeter["buildPhases"] as? [[String: Any]])
    let frameworks = try #require(
      phases.first { $0["type"] as? String == "com.apple.buildphase.frameworks" }
    )
    let linked = try #require((frameworks["buildFiles"] as? [[String: Any]])?.first)
    // Products are referenced through their target, never as files.
    #expect(linked["targetReference"] != nil)
    #expect(linked["fileReference"] == nil)
    let headers = try #require(
      phases.first { $0["type"] as? String == "com.apple.buildphase.headers" }
    )
    let visibility = (headers["buildFiles"] as? [[String: Any]])?.map { $0["headerVisibility"] as? String }
    #expect(visibility == ["public", "private"])
  }

  @Test func signaturesAreDeterministic() throws {
    let first = try translateSample().workspace.encodedPIF()
    let second = try translateSample().workspace.encodedPIF()
    #expect(first == second)
    // Pretty-printing changes the layout, not the content or signatures.
    let pretty = try translateSample().workspace.encodedPIF(prettyPrinted: true)
    let compact = try JSONSerialization.jsonObject(with: first) as? NSArray
    #expect(try JSONSerialization.jsonObject(with: pretty) as? NSArray == compact)
  }

  @Test func escapesLiteralPaths() {
    #expect(PIF.literal("/a/$(b)/$c") == "/a/$$(b)/$$c")
  }
}
