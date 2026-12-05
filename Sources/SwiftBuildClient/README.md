# Building Xcode projects with swift-build

Prototype support for Xcode projects as Swift Bundler subprojects
([#284](https://github.com/moreSwift/swift-bundler/issues/284)). Three layers,
each usable on its own:

| Module | Depends on | Does |
|---|---|---|
| `SwiftBuildClient` | Foundation | Models swift-build's wire formats (PIF, build requests); finds, provisions and runs `swbuild`; renders its event stream |
| `XcodeProjBuild` | `SwiftBuildClient`, XcodeProj | Translates `.xcodeproj`/`.xcworkspace` into PIF; selects targets; builds and collects products |
| `swift-xcodebuild`, `XcodeProjBuilder` | `XcodeProjBuild` | An xcodebuild-flavoured CLI, and a Swift Bundler `[builders]` builder |

## Why PIF, and why `swbuild` out of process

Xcode itself never builds `.xcodeproj` files directly: it converts them to
PIF (Project Interchange Format) and hands that to its build system, which is
now open source as [swift-build](https://github.com/swiftlang/swift-build).
`swbuild build <file>.pif` builds a PIF file directly (for an `.xcodeproj` it
would shell out to `xcodebuild -dumpPIF`, i.e. need Xcode). So the only piece
missing for Xcode-free builds is the `.xcodeproj` → PIF translation, which is
mechanical: PIF is close to a 1:1 serialisation of Xcode's object model.

swift-build is driven as a process rather than linked:

- **No new build requirements for Swift Bundler.** swift-build needs Swift 6.2+
  and macOS 15+ to build; Swift Bundler supports much older toolchains and
  deployment targets, which linking would raise for everyone.
- **Packagers can supply their own swift-build.** Nix, for example, patches
  swift-build to find tools in the store; a vendored copy would be unpatched.
- **Stable boundary.** The PIF and `SWBBuildRequest` JSON are swift-build's
  public interchange formats (SwiftPM and Xcode produce them), so the client
  tracks a format rather than an API.

`swbuild` is located (see `SwiftBuildInstallation.locate`) via `-swbuild`,
`$SWBUILD`, next to the running executable, `PATH`, then the active toolchain.
If none is found, `SwiftBuildProvisioner` builds the swift-build release tag
matching the active Swift toolchain (`swift-6.3.3-RELEASE` for Swift 6.3.3)
once, into `~/Library/Caches/swift-bundler/swift-build` (or
`$XDG_CACHE_HOME/swift-bundler/swift-build`). Matching the toolchain
guarantees it compiles and agrees with the toolchain's specs.

> Use swift-build 6.4.1 or newer. Earlier releases can deadlock while probing
> the compiler, because they drain a subprocess's stdout and stderr one after
> the other (fixed upstream in swiftlang/swift-build#1315). With Command Line
> Tools' clang, the probe's output is larger than a pipe buffer, so the build
> hangs before compiling anything.

## The PIF in one page

The authoritative definitions are swift-build's loader
(`Sources/SWBCore/ProjectModel`) and producer (`Sources/SWBProjectModel`).
The rules that matter for an emitter:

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
- Xcode 16 synchronised folders don't exist in PIF. The translator expands
  them from disk and synthesises each target's build files, honouring
  membership, header-visibility and build-phase exception sets.

## Build requests

`swbuild build <pif> --buildRequestFile <json>` replaces the whole request.
It's decoded with synthesized `Codable`, so every non-optional property of
`SWBBuildRequest` must be present (see `BuildRequest.json`). Setting overrides
(`NAME=value` on the command line) go in `parameters.overrides.commandLine`.
Products land in `<derivedData>/Build/Products/<configuration><platform suffix>`,
as with xcodebuild.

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
(`ENABLE_MODULE_VERIFIER`, `SDK_STAT_CACHE_ENABLE`, `GENERATE_*TEXT_BASED_STUBS`), and avoids precompiled prefix
headers (`GCC_PRECOMPILE_PREFIX_HEADER`) with upstream clang, which compiles a
header built with `-fmodule-name` as a C++20 module interface. It uses command-line
overrides, unless the caller passed those settings itself. That beats the
project's own values on purpose: the step can't run without its tool. DocC catalogs are dropped during translation, because swift-build
resolves `docc` for any target that has one, even when it isn't building
documentation.
