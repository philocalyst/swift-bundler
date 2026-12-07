import Foundation
import Testing

@_spi(Testing) import SwiftBuild
@testable import XcodeProjBuild

@Suite struct ToolchainTests {
  /// A scratch directory with an executable at each of `tools` (relative
  /// paths), removed when the test ends.
  final class Scratch {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("XcodeProjBuildTests-\(UUID().uuidString)")

    init(_ tools: [String]) throws {
      for tool in tools {
        let url = root.appendingPathComponent(tool)
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(),
          withIntermediateDirectories: true
        )
        FileManager.default.createFile(
          atPath: url.path,
          contents: Data(),
          attributes: [.posixPermissions: 0o755]
        )
      }
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    deinit { try? FileManager.default.removeItem(at: root) }
  }

  @Test func findsStandaloneToolchainsOnThePath() throws {
    let scratch = try Scratch(["nix/bin/swiftc", "swift.org/usr/bin/swiftc"])
    let nix = Toolchain.detect(environment: ["PATH": scratch.url("nix/bin").path])
    #expect(nix.kind == .standalone(scratch.url("nix").resolvingSymlinksInPath()))
    // swift.org and Linux toolchains keep their tools in usr/bin.
    let swiftOrg = Toolchain.detect(environment: ["PATH": scratch.url("swift.org/usr/bin").path])
    #expect(swiftOrg.kind == .standalone(scratch.url("swift.org").resolvingSymlinksInPath()))
  }

  @Test func leavesAppleToolchainsToSwiftBuild() {
    #expect(Toolchain.detect(environment: ["PATH": "/nonexistent"]).kind == .appleDeveloperDirectory)
    #if os(macOS)
      #expect(
        Toolchain.isAppleTool(
          URL(fileURLWithPath: "/Library/Developer/CommandLineTools/usr/bin/clang")
        )
      )
      #expect(
        Toolchain.isAppleTool(
          URL(
            fileURLWithPath: "/Applications/Xcode-26.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
          )
        )
      )
      #expect(Toolchain.isAppleTool(URL(fileURLWithPath: "/usr/bin/clang")))
      #expect(
        !Toolchain.isAppleTool(URL(fileURLWithPath: "/nix/store/abc-clang-wrapper-21/bin/clang"))
      )
      #expect(
        Toolchain.appleDeveloperDirectory(environment: ["DEVELOPER_DIR": "/Dev"])?.path == "/Dev"
      )
    #endif
  }

  @Test func locatesToolsInDeveloperDirectoriesThenThePath() throws {
    let scratch = try Scratch([
      "Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang",
      "Xcode.app/Contents/Developer/usr/bin/tapi",
      "nix/bin/clang",
    ])
    let tools = ToolLocator(
      developerDirectories: [scratch.url("Xcode.app/Contents/Developer")],
      searchPath: [scratch.url("nix/bin")]
    )
    #expect(tools.locate("clang")?.path.contains("XcodeDefault.xctoolchain") == true)
    #expect(tools.isAvailable("tapi"))
    #expect(!tools.isAvailable("modules-verifier"))
    #expect(tools.isAppleClang())

    // Nix: only upstream clang, from the store.
    let nix = ToolLocator(developerDirectories: [], searchPath: [scratch.url("nix/bin")])
    #expect(!nix.isAppleClang())
  }

  @Test func disablesStepsWhoseXcodeToolsAreMissing() {
    let noVerifier = { (tool: String) in tool != "modules-verifier" }
    let (overrides, notes) = ToolFallback.overrides(
      adding: [:],
      isAvailable: noVerifier,
      isAppleClang: { true }
    )
    #expect(overrides == ["ENABLE_MODULE_VERIFIER": "NO"])
    #expect(notes.count == 1)

    // Explicit settings always win; each tool is probed once.
    var probed: [String] = []
    let explicit = ToolFallback.overrides(
      adding: ["ENABLE_MODULE_VERIFIER": "YES"],
      isAvailable: { probed.append($0); return false },
      isAppleClang: { true }
    )
    #expect(
      explicit.overrides == [
        "ENABLE_MODULE_VERIFIER": "YES", "SDK_STAT_CACHE_ENABLE": "NO",
        "GENERATE_TEXT_BASED_STUBS": "NO", "GENERATE_INTERMEDIATE_TEXT_BASED_STUBS": "NO",
      ]
    )
    #expect(probed == ["clang-stat-cache", "tapi"])
  }

  @Test func avoidsPrecompiledPrefixHeadersWithUpstreamClang() {
    // Nix's clang is upstream LLVM's.
    let upstream = ToolFallback.overrides(
      adding: [:],
      isAvailable: { _ in true },
      isAppleClang: { false }
    )
    #expect(upstream.overrides == ["GCC_PRECOMPILE_PREFIX_HEADER": "NO"])

    var probes = 0
    let apple = ToolFallback.overrides(
      adding: [:], isAvailable: { _ in true }, isAppleClang: { probes += 1; return true }
    )
    #expect(apple.overrides.isEmpty)
    #expect(probes == 1)
  }
}

@Suite struct RequestTests {
  @Test func buildsRequestsLikeXcodebuild() throws {
    let derivedData = URL(fileURLWithPath: "/tmp/dd")
    let parameters = XcodeBuild.buildParameters(
      action: .install, configuration: "Release", overrides: ["A": "B"], derivedData: derivedData
    )
    #expect(parameters.action == "install")
    #expect(parameters.configurationName == "Release")
    #expect(parameters.arenaInfo?.buildProductsPath == "/tmp/dd/Build/Products")
    #expect(parameters.arenaInfo?.buildIntermediatesPath == "/tmp/dd/Build/Intermediates.noindex")
    var expected = SWBSettingsTable()
    expected.set(value: "B", for: "A")
    #expect(parameters.overrides.commandLine == expected)

    let targets = try translateSample().allTargets
    let request = XcodeBuild.buildRequest(parameters, targets: targets)
    #expect(request.configuredTargets.map(\.guid) == targets.map(\.guid))
    #expect(request.useImplicitDependencies)
  }

  /// Without derived data locations, the projects' own SYMROOT and OBJROOT
  /// apply, as with xcodebuild without -derivedDataPath.
  @Test func leavesBuildLocationsToProjectsWhenAsked() {
    let parameters = XcodeBuild.buildParameters(
      action: .build, configuration: "Release", overrides: [:],
      derivedData: URL(fileURLWithPath: "/tmp/dd"), buildLocations: .projectSettings
    )
    #expect(parameters.arenaInfo?.derivedDataPath == "/tmp/dd")
    #expect(parameters.arenaInfo?.buildProductsPath == "")
    #expect(parameters.arenaInfo?.buildIntermediatesPath == "")
    #expect(parameters.arenaInfo?.pchPath == "")
  }

  @Test func asksSwiftBuildWhereProductsAre() async throws {
    let targets = try translateSample().allTargets
    let parameters = XcodeBuild.buildParameters(
      action: .build, configuration: "Release", overrides: [:],
      derivedData: URL(fileURLWithPath: "/tmp/dd")
    )
    let products = FileManager.default.temporaryDirectory.appendingPathComponent(
      "products-\(UUID().uuidString)"
    )
    defer { try? FileManager.default.removeItem(at: products) }
    // Only Greeter's product exists.
    let framework = products.appendingPathComponent("Custom-Name.framework")
    try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)

    let located = try await XcodeBuild.locateProducts(of: targets, parameters: parameters) { setting, guid throws(
      BuildSession.Error
    ) in
      switch setting {
        case "TARGET_BUILD_DIR": products.path
        // The name comes from settings, not from the project file.
        case "FULL_PRODUCT_NAME": guid == targets[0].guid ? "Custom-Name.framework" : "missing"
        default: ""
      }
    }
    #expect(located.map(\.target) == ["Greeter"])
    #expect(located.first?.location.path == framework.path)
  }
}

@Suite struct BuildLogTests {
  final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var value: [String] { lock.withLock { lines } }
    func append(_ line: String) { lock.withLock { lines.append(line) } }
  }

  static func diagnostic(
    _ kind: SwiftBuildMessage.DiagnosticInfo.Kind,
    _ message: String,
    task: Int? = nil
  ) -> SwiftBuildMessage {
    .diagnostic(
      SwiftBuildMessage.DiagnosticInfo(
        kind: kind,
        location: .path("/src/a.c", fileLocation: .textual(line: 3, column: 7)),
        locationContext: task.map { .task(taskID: $0, targetID: 1) } ?? .global,
        locationContext2: .init(targetID: task.map { _ in 1 }),
        component: .default,
        message: message,
        appendToOutputStream: false
      )
    )
  }

  static func task(_ id: Int, _ description: String) -> SwiftBuildMessage {
    .taskStarted(
      .init(
        taskID: id, targetID: 1, taskSignature: "sig\(id)", parentTaskID: nil, ruleInfo: "",
        interestingPath: nil, commandLineDisplayString: "cc a.c", executionDescription: description,
        serializedDiagnosticsPaths: []
      )
    )
  }

  static func output(_ text: String, task: Int) -> SwiftBuildMessage {
    // As swift-build sends it: the task's ID, but not always its signature.
    .output(
      .init(
        data: Data(text.utf8), locationContext: .task(taskID: task, targetID: 1),
        locationContext2: .init(targetID: 1)
      )
    )
  }

  static func completed(_ id: Int, _ result: SwiftBuildMessage.TaskCompleteInfo.Result) -> SwiftBuildMessage {
    .taskComplete(.init(taskID: id, taskSignature: "sig\(id)", result: result, signalled: false))
  }

  /// Verbose logs are xcodebuild's: rule info with the target, then the
  /// indented working directory and command line, which CMake parses.
  @Test func logsTasksLikeXcodebuildWhenVerbose() throws {
    let lines = Lines()
    let log = BuildLog(verbose: true) { lines.append($0) }
    log.handle(
      .targetStarted(
        .init(
          targetID: 1, targetGUID: "T", targetName: "probe", type: .native, projectName: "Probe",
          projectPath: try AbsolutePath(validating: "/src/Probe.xcodeproj"),
          projectIsPackage: false,
          projectNameIsUniqueInWorkspace: true, configurationName: "Release",
          configurationIsDefault: true, sdkroot: nil
        )
      )
    )
    log.handle(
      .taskStarted(
        .init(
          taskID: 2, targetID: 1, taskSignature: "sig", parentTaskID: nil,
          ruleInfo: "Ld /build/Release/probe normal", interestingPath: nil,
          commandLineDisplayString: "    cd /src\n    /bin/clang -o /build/Release/probe\n",
          executionDescription: "Link probe", serializedDiagnosticsPaths: []
        )
      )
    )

    #expect(
      lines.value == [
        "=== probe (Probe) ===", "",
        "Ld /build/Release/probe normal (in target 'probe' from project 'Probe')",
        "    cd /src\n    /bin/clang -o /build/Release/probe",
      ]
    )
  }

  @Test func rendersDiagnosticsOnceWithLocations() {
    let lines = Lines()
    let log = BuildLog(verbose: false, log: lines.append)
    log.handle(Self.diagnostic(.error, "docc is not absolute"))
    // Every diagnostic is followed by an unstructured copy.
    log.handle(.buildDiagnostic(.init(message: "docc is not absolute")))
    log.handle(Self.diagnostic(.warning, "unused variable"))
    #expect(
      lines.value == [
        "/src/a.c:3:7: error: docc is not absolute",
        "/src/a.c:3:7: warning: unused variable"
      ]
    )
    #expect(log.errors == ["/src/a.c:3:7: error: docc is not absolute"])
  }

  @Test func showsOutputOfFailedTasksOnly() {
    let lines = Lines()
    let log = BuildLog(verbose: false, log: lines.append)
    log.handle(Self.task(1, "Compile a.c"))
    log.handle(Self.output("chatter\n", task: 1))
    log.handle(Self.completed(1, .success))
    log.handle(Self.task(2, "Run script"))
    log.handle(Self.output("script: command not found\n", task: 2))
    log.handle(Self.completed(2, .failed))
    // A failure that structured errors explain isn't repeated as raw output.
    log.handle(Self.task(3, "Compile b.c"))
    log.handle(Self.output("b.c:1: error: nope\n", task: 3))
    log.handle(Self.diagnostic(.error, "nope", task: 3))
    log.handle(Self.completed(3, .failed))
    log.handle(.buildCompleted(.init(result: .failed)))

    #expect(
      lines.value == [
        "Compile a.c", "Run script", "script: command not found", "Compile b.c",
        "/src/a.c:3:7: error: nope", "** BUILD FAILED **",
      ]
    )
    #expect(log.errors == ["Run script failed", "/src/a.c:3:7: error: nope", "Compile b.c failed"])
    #expect(log.result == .failed)
  }
}

/// Builds the fixture for real, with swift-build running in this process.
@Suite(.serialized) struct EndToEndTests {
  static func options(derivedData: URL) -> XcodeBuild.Options {
    var options = XcodeBuild.Options(container: sampleProject, derivedDataPath: derivedData)
    options.targets = .scheme("Everything")
    options.overrides["CODE_SIGNING_ALLOWED"] = "NO"
    return options
  }

  static func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "XcodeProjBuildTests-\(UUID().uuidString)"
    )
  }

  @Test(.enabled(if: Host.isMacOS)) func buildsTheSampleProject() async throws {
    let derivedData = Self.scratch()
    defer { try? FileManager.default.removeItem(at: derivedData) }

    let result = try await XcodeBuild.run(Self.options(derivedData: derivedData)) { print($0) }

    #expect(result.products.map(\.target) == ["Greeter", "hello"])
    let framework = try #require(result.products.first { $0.target == "Greeter" }).location
    #expect(
      framework.path.hasPrefix(derivedData.appendingPathComponent("Build/Products/Release/").path)
    )
    // A real versioned framework bundle, headers in place.
    for path in [
      "Versions/A/Greeter", "Headers/Greeter.h", "PrivateHeaders/GreeterPrivate.h",
      "Resources/en.lproj/Greeting.strings",
      // From the Copy Files phase with an Xcode 26 `dstSubfolder`.
      "Resources/util.h",
    ] {
      #expect(
        FileManager.default.fileExists(atPath: framework.appendingPathComponent(path).path),
        "\(path)"
      )
    }

    // The tool links the static library and only the non-excluded synced sources.
    let hello = try #require(result.products.first { $0.target == "hello" }).location
    let output = try Self.output(of: hello)
    #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "42!")
  }

  static func output(of executable: URL) throws -> String {
    let process = Process()
    process.executableURL = executable
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    process.waitUntilExit()
    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  }

  /// Without derived data locations, products go where the project says:
  /// by default `build/<configuration>` next to it.
  @Test(.enabled(if: Host.isMacOS)) func buildsIntoProjectLocations() async throws {
    let scratch = Self.scratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    try FileManager.default.copyItem(at: sampleProject.deletingLastPathComponent(), to: scratch)
    var options = Self.options(derivedData: scratch.appendingPathComponent("DerivedData"))
    options.container = scratch.appendingPathComponent(sampleProject.lastPathComponent)
    options.buildLocations = .projectSettings
    options.targets = .named(["hello"])

    let result = try await XcodeBuild.run(options) { _ in }

    let hello = try #require(result.products.first).location
    #expect(
      hello.resolvingSymlinksInPath()
        == scratch.appendingPathComponent("build/Release/hello").resolvingSymlinksInPath()
    )
    #expect(try Self.output(of: hello).trimmingCharacters(in: .whitespacesAndNewlines) == "42!")
  }

  /// With shared derived data, each build reports its own products, never
  /// another platform's or configuration's.
  @Test(.enabled(if: Host.isMacOS)) func locatesProductsPerPlatformAndConfiguration() async throws {
    let derivedData = Self.scratch()
    defer { try? FileManager.default.removeItem(at: derivedData) }
    var options = Self.options(derivedData: derivedData)
    options.targets = .named(["Greeter"])

    func build(_ options: XcodeBuild.Options) async throws -> URL {
      let result = try await XcodeBuild.run(options) { _ in }
      return try #require(result.products.first).location
    }

    let macOS = try await build(options)
    var catalyst = options
    catalyst.sdk = "macosx"
    catalyst.sdkVariant = "iosmac"
    let catalystProduct = try await build(catalyst)
    var debug = options
    debug.configuration = "Debug"
    let debugProduct = try await build(debug)

    let products = derivedData.appendingPathComponent("Build/Products")
    #expect(macOS.deletingLastPathComponent().lastPathComponent == "Release")
    #expect(catalystProduct.deletingLastPathComponent().lastPathComponent == "Release-maccatalyst")
    #expect(debugProduct.deletingLastPathComponent().lastPathComponent == "Debug")
    #expect([macOS, catalystProduct, debugProduct].allSatisfy { $0.path.hasPrefix(products.path) })
  }

  /// `install` puts products in `$(DSTROOT)$(INSTALL_PATH)`, not the products
  /// directory.
  @Test(.enabled(if: Host.isMacOS)) func locatesInstalledProducts() async throws {
    let scratch = Self.scratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    var options = Self.options(derivedData: scratch.appendingPathComponent("DerivedData"))
    options.targets = .named(["hello"])
    options.action = .install
    options.overrides["DSTROOT"] = scratch.appendingPathComponent("Root").path
    options.overrides["INSTALL_PATH"] = "/usr/local/bin"

    let result = try await XcodeBuild.run(options) { _ in }
    let hello = try #require(result.products.first).location
    #expect(hello.path == scratch.appendingPathComponent("Root/usr/local/bin/hello").path)
  }
}

enum Host {
  static var isMacOS: Bool {
    #if os(macOS)
      true
    #else
      false
    #endif
  }
}
