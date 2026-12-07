# Xcode projects as dependencies

Build products of Xcode projects (such as frameworks only distributed as
`.xcodeproj`s) as part of your app, without Xcode.

## Overview

> Warning: This is a prototype. Its configuration and behaviour may change.

Some libraries, particularly macOS frameworks like
[Syphon](https://github.com/Syphon/Syphon-Framework), only come with an Xcode
project. Swift Bundler can build them as subprojects using the
`XcodeProjBuilder` builder, which translates the Xcode project into the format
used by [swift-build](https://github.com/swiftlang/swift-build) (Xcode's
open-source build system) and builds it with swift-build, linked into the
builder. Xcode isn't required; the Command Line Tools are enough.

The builder lives in the `swift-xcodebuild` package, in the `swift-xcodebuild`
directory of the Swift Bundler repository. It's a package of its own because
swift-build needs macOS 14 and Swift 6.2 or newer, which Swift Bundler itself
doesn't.

## Using an Xcode project as a subproject

Swift Bundler builds named builders from your package, so add the
`swift-xcodebuild` package as a dependency. SwiftPM can't depend on a
subdirectory of a Git repository, so use a local checkout of Swift Bundler.
Because swift-build requires macOS 14, your package has to declare macOS 14 or
newer too:

```swift
// swift-tools-version:6.2
let package = Package(
  name: "MyApp",
  platforms: [.macOS(.v14)],
  dependencies: [
    .package(path: "../swift-bundler/swift-xcodebuild"),
  ],
  targets: [
    .executableTarget(name: "MyApp"),
  ]
)
```
*Package.swift*

Then declare the builder and the project in `Bundler.toml`:

```toml
[apps.MyApp]
product = "MyApp"
identifier = "com.example.MyApp"
version = "0.1.0"
dependencies = ["syphon.Syphon"]

[builders.xcodeproj]
product = "XcodeProjBuilder"
kind = "wholeProject"

[projects.syphon]
source = "git(https://github.com/Syphon/Syphon-Framework)"
revision = "f4761677a45b8034a3c2069ec0f3d2553da81fba"
builder = "xcodeproj"

[projects.syphon.products.Syphon]
type = "framework"
```
*Bundler.toml*

Each product names a target of the Xcode project (or the product it builds,
e.g. `Foo` for `libFoo.dylib`). The builder uses the workspace or project at
the root of the project's source, and builds the requested targets for the
platform (including Mac Catalyst), architectures and configuration (`debug` →
`Debug`, `release` → `Release`) that Swift Bundler is building for. With a
Swift Bundler too old to say which products it needs, every target except
unit and UI test bundles is built.

`framework` products are copied next to your app's other build products and
put on the compiler and linker's framework search paths, so `import Syphon`
just works. They're embedded in the app's `Frameworks` directory like any
other dynamic dependency. Swift Bundler only embeds libraries and frameworks
whose install names start with `@rpath/`, so the builder overrides
`DYLIB_INSTALL_NAME_BASE` to `@rpath` (projects often install frameworks at
`@executable_path/../Frameworks` or an absolute path). A project that sets
`LD_DYLIB_INSTALL_NAME` itself keeps its install name.

## swift-xcodebuild

The same pipeline is available as a standalone, xcodebuild-flavoured command,
which is handy for checking that a project builds before adding it as a
subproject, and in package managers:

```sh
cd swift-bundler/swift-xcodebuild
swift run swift-xcodebuild -project Syphon.xcodeproj -list
swift run swift-xcodebuild -project Syphon.xcodeproj -target Syphon \
  -configuration Release -productsPath out CODE_SIGNING_ALLOWED=NO
```

It supports `-project`, `-workspace`, `-target`, `-alltargets`, `-scheme`
(a workspace's or a project's shared schemes), `-configuration`, `-sdk`,
`-destination` (its `platform` and `variant`), `-arch`, `-jobs`,
`-derivedDataPath`, `NAME=value` build setting overrides and the `build`,
`install`, `installhdrs`, `installapi`, `analyze` and `clean` actions, plus:

- `-productsPath <dir>`: copy the built products into `<dir>`.
- `-dumpPIF <file>`: write the translated project instead of building.
- `-json`: print the built products (or `-list`) as JSON.
- `-metalSources copy`: copy `.metal` files into the product's resources
  instead of compiling them (see below).
- `-includeDocumentationCatalogs`: keep DocC catalogs (see below).

The `docbuild` action is rejected: it needs DocC, which ships with Xcode.

As with xcodebuild, products go where the projects' `SYMROOT` and `OBJROOT`
put them (`build/` next to each project, by default) unless
`-derivedDataPath` is given, and `-verbose` logs each task's command line in
xcodebuild's format. Together with `-parallelizeTargets` and
`-hideShellScriptEnvironment`, which are accepted and ignored, that's what
CMake's Xcode generator relies on. To use the generator, put
`swift-xcodebuild` on `PATH` as `xcodebuild` (with `-verbose`, which CMake
needs to find the compilers), next to an `xcode-select` that prints the
`Contents/Developer` directory of an `Xcode.app` with a `Contents/version.plist`:
CMake reads the Xcode version from there.

swift-xcodebuild and XcodeProjBuilder load swift-build's resources from the
`SwiftBuild_*.bundle` directories (`*.resources` on Linux) that `swift build`
puts next to them. To install either somewhere else, copy those directories
along with it.

## Building without Xcode

Xcode projects assume Xcode's tools are present. With only the Command Line
Tools, a swift.org toolchain or Nix, some aren't, so builds adapt:

- Steps that only check or speed up the build are turned off when their tool
  is missing: module verification (`modules-verifier`), the SDK stat cache
  (`clang-stat-cache`) and text-based stubs (`tapi`).
- With an upstream (non-Apple) clang, as in Nix, prefix headers are included
  instead of precompiled: upstream clang rejects precompiling them for
  framework targets.
- Each of these prints a note. Passing the setting as an override
  (`NAME=value`) always wins; values set in the project are overridden, since
  the step would fail anyway.
- DocC catalogs (`.docc`) are left out of Compile Sources. Plain builds never
  use them, but swift-build looks for `docc` as soon as a target has one.
- Metal shaders can't be compiled without Xcode's Metal toolchain. If the code
  compiles them at runtime (`newLibraryWithSource:`), pass
  `-metalSources copy` to ship the `.metal` sources as resources instead (for
  `XcodeProjBuilder`, set `XCODEPROJ_BUILDER_METAL_SOURCES=copy` when running
  Swift Bundler). This changes what the product contains, so it's never
  automatic.

## Which toolchain is used

swift-build runs inside the builder (or `swift-xcodebuild`), so there's
nothing to install separately. It builds with the toolchain whose `swiftc`
comes first on `PATH`: Xcode's or the Command Line Tools' (swift-build finds
those itself, as Xcode does), or a standalone toolchain such as swift.org's or
Nix's.

## Nix

`nix/swift-xcodebuild` packages `swift-xcodebuild` together with a setup hook
that replaces `xcbuildHook`. It installs products by kind, with frameworks in
`Library/Frameworks`:

```nix
stdenv.mkDerivation {
  # ...
  nativeBuildInputs = [ swift-xcodebuild ];
  swiftXcodebuildFlags = [ "-target" "Syphon" "-configuration" "Release" "-metalSources" "copy" ];
}
```

## Limitations

- Swift package dependencies of Xcode targets aren't supported yet. Targets
  using them fail with an explanatory error.
- Compiling Metal shaders needs the Metal toolchain, which ships with Xcode.
- There's no `docbuild` action (it needs DocC, which ships with Xcode).
