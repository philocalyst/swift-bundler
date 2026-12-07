# swift-xcodebuild: building Xcode projects with swift-build

Builds Xcode projects and workspaces without Xcode, for Swift Bundler
subprojects and as a standalone, xcodebuild-flavoured command. Three layers,
each usable on its own:

| Module | Depends on | Does |
|---|---|---|
| `SwiftBuildPIF` | `SWBProtocol` | An `Encodable` model of swift-build's PIF |
| `XcodeProjBuild` | `SwiftBuildPIF`, `SwiftBuild`, `SWBBuildService`, XcodeProj | Translates `.xcodeproj`/`.xcworkspace` into PIF; selects targets; builds them with swift-build in-process and locates their products |
| `swift-xcodebuild`, `XcodeProjBuilder` | `XcodeProjBuild` | An xcodebuild-flavoured CLI, and a Swift Bundler `[builders]` builder |

```sh
cd swift-xcodebuild
swift run swift-xcodebuild -project Syphon.xcodeproj -list
swift run swift-xcodebuild -project Syphon.xcodeproj -target Syphon \
  -configuration Release -productsPath out CODE_SIGNING_ALLOWED=NO
```

## Why PIF, and why a package of its own

Xcode itself never builds `.xcodeproj` files directly: it converts them to
PIF (Project Interchange Format) and hands that to its build system, which is
now open source as [swift-build](https://github.com/swiftlang/swift-build).
swift-build builds PIF directly (for an `.xcodeproj` it would run
`xcodebuild -dumpPIF`, i.e. need Xcode). So the only piece missing for
Xcode-free builds is the `.xcodeproj` → PIF translation, which is mechanical:
PIF is close to a 1:1 serialisation of Xcode's object model.

swift-build is linked and its build service runs in this process, exactly as
SwiftPM runs it (`SWBBuildService(connectionMode: .inProcessStatic(…))`; see
`SwiftBuildSystem.swift` in SwiftPM). The translated workspace is written to
`<derivedData>/swift-xcodebuild/workspace.pif` and loaded from there; build
requests are `SWBBuildRequest` values; build events arrive as typed
`SwiftBuildMessage`s; and products are located by evaluating
`$(TARGET_BUILD_DIR)/$(FULL_PRODUCT_NAME)` with the build's own parameters.
Nothing is run besides what swift-build itself runs during a build.

swift-build needs macOS 14 and Swift 6.2 or newer, while Swift Bundler supports
much older ones. SwiftPM checks platform requirements across the whole package
graph, so this lives in a nested package (depending on Swift Bundler for
`SwiftBundlerBuilders`) rather than in Swift Bundler's own manifest. swift-build
is pinned by revision (its tags aren't semantic versions), currently
`swift-6.4.2-RELEASE`.

### The toolchain

The toolchain is the one whose `swiftc` comes first on `PATH`, found on the
file system (symlinks resolved), as SwiftPM does. If it belongs to Xcode or
the Command Line Tools (or is one of the `/usr/bin` shims that run the active
developer directory's tools), swift-build registers it itself, as for Xcode's
own builds. Anything else (swift.org, Nix, Linux) is passed to swift-build as a
standalone toolchain.

### Installing

swift-build loads its specifications (`.xcspec`s) and other resources from
SwiftPM resource bundles: the `SwiftBuild_*.bundle` directories (`*.resources`
on Linux) that `swift build` puts next to the executables. An installed
`swift-xcodebuild` or `XcodeProjBuilder` needs those directories beside it;
without them swift-build fails to start.

## The PIF in one page

The authoritative definitions are swift-build's loader
(`Sources/SWBCore/ProjectModel`) and its key constants
(`Sources/SWBProtocol/PIFKeyConstants.swift`, which the encoder uses for every
key). swift-build's own producer models (`SwiftBuild.ProjectModel`,
`SWBProjectModel`) are shaped around SwiftPM and can't express variant and
version groups, per-file compiler flags, base `.xcconfig`s or legacy targets,
so `SwiftBuildPIF` is a model of its own. The rules that matter for an emitter:

- The file is a JSON array of `{type, signature, contents}` objects, the
  workspace first. The workspace lists project *signatures*, and each project
  lists target *signatures*. Everything else refers to objects by *GUID*.
- Booleans are the strings `"true"`/`"false"`. Build-setting values must be
  strings or arrays of strings; anything else crashes the build service later.
- Group-tree GUIDs and target product-reference GUIDs share one namespace
  across the whole workspace. Products are therefore left out of the group
  tree, and build files refer to another target's product with
  `targetReference` (the target's GUID), never a file reference.
- Groups and variant groups need a `name`. The key `data` is reserved, so
  never emit it.
- Paths are build setting expressions; literal paths are escaped with
  `PIF.literal` (`$` → `$$`).
- Xcode 16 synchronised folders don't exist in PIF. The translator expands
  them from disk and synthesises each target's build files, honouring
  membership, header-visibility and build-phase exception sets.

## Builds

`XcodeBuild.run` builds with xcodebuild's derived data layout by default:
products land in `<derivedData>/Build/Products/<configuration><platform suffix>`
(or, for `install`, in `$(DSTROOT)$(INSTALL_PATH)`). With
`BuildLocations.projectSettings` (what `swift-xcodebuild` uses without
`-derivedDataPath`, like xcodebuild) the arena's paths are left empty, so
`SYMROOT`, `OBJROOT` and `SHARED_PRECOMPS_DIR` come from the projects. Setting
overrides (`NAME=value` on the command line) are command-line settings, as
with xcodebuild. Products
are located by asking swift-build, so settings from `.xcconfig`s and
overrides, the platform, the configuration and the action are all accounted
for. The `docbuild` action isn't supported: it needs DocC, which ships with
Xcode.

Workspaces' and projects' shared schemes (`xcshareddata/xcschemes`) are both
usable with `-scheme`.

## Not supported yet

- Swift package dependencies of Xcode targets (`XCSwiftPackageProductDependency`).
  Targets that use them fail with a clear diagnostic. A follow-up could
  generate SwiftPM's PIF for those packages and merge it into the workspace,
  which is how Xcode does it.
- Configuration files referenced from inside synchronised folders (Xcode 16's
  `baseConfigurationReferenceAnchor`), pending support in XcodeProj.
- Compiling Metal shaders when the Metal toolchain isn't installed. It's part
  of Xcode, not the Command Line Tools. `MetalSources.copy` ships the sources
  instead, retyped as `text` so that swift-build's build rules (which apply in
  Copy Bundle Resources too) copy rather than compile them.

## Xcode-only tools

swift-build runs a few tools that ship only with Xcode. `ToolFallback` (in
XcodeProjBuild) turns off the optional steps whose tool is missing
(`ENABLE_MODULE_VERIFIER`, `SDK_STAT_CACHE_ENABLE`, `GENERATE_*TEXT_BASED_STUBS`),
and avoids precompiled prefix headers (`GCC_PRECOMPILE_PREFIX_HEADER`) with
upstream clang, which compiles a header built with `-fmodule-name` as a C++20
module interface. It uses command-line overrides, unless the caller passed
those settings itself. That beats the project's own values on purpose: the
step can't run without its tool.

Tools are looked for on the file system only, as swift-build finds them: in
the developer directory swift-build settled on, then the Apple developer
directory (`$DEVELOPER_DIR`, else `xcode-select`'s choice, read from its
symlink), each in `usr/bin` and `Toolchains/XcodeDefault.xctoolchain/usr/bin`,
then on `PATH`. Whether clang is Apple's is judged by where it is: Apple's
clang only comes inside an Xcode or the Command Line Tools
(`/Library/Developer/CommandLineTools`, or `…/Contents/Developer` in an app
bundle), or as the `/usr/bin` shim that runs one of those, and no other clang
(swift.org's, Nix's) is installed there.

DocC catalogs are dropped during translation, because swift-build resolves
`docc` for any target that has one, even when it isn't building documentation.
