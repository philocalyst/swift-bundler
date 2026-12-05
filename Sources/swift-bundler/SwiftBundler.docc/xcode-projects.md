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
open-source build system) and builds it with swift-build directly. Xcode isn't
required; the Command Line Tools are enough.

## Using an Xcode project as a subproject

Add Swift Bundler as a dependency of your package (if it isn't already) so
that its `XcodeProjBuilder` product is available, then declare the builder and
the project in `Bundler.toml`:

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
platform, architectures and configuration (`debug` → `Debug`, `release` →
`Release`) that Swift Bundler is building for.

`framework` products are copied next to your app's other build products and
put on the compiler and linker's framework search paths, so `import Syphon`
just works. They're embedded in the app's `Frameworks` directory like any
other dynamic dependency.

## swift-xcodebuild

The same pipeline is available as a standalone, xcodebuild-flavoured command,
which is handy for checking that a project builds before adding it as a
subproject, and in package managers:

```sh
swift run swift-xcodebuild -project Syphon.xcodeproj -list
swift run swift-xcodebuild -project Syphon.xcodeproj -target Syphon \
  -configuration Release -productsPath out CODE_SIGNING_ALLOWED=NO
```

It supports `-project`, `-workspace`, `-target`, `-alltargets`, `-scheme`,
`-configuration`, `-sdk`, `-arch`, `-derivedDataPath`, `NAME=value` build
setting overrides and the `build`, `install` and `clean` actions, plus:

- `-productsPath <dir>`: copy the built products into `<dir>`.
- `-dumpPIF <file>`: write the translated project instead of building.
- `-json`: print the built products (or `-list`) as JSON.

## Where swift-build comes from

The builder needs swift-build's `swbuild` command. It's found through
`$SWBUILD`, `PATH` or the active Swift toolchain. If none of those has it, the
swift-build release matching your Swift toolchain (6.2 or newer) is built from
source once and cached. swift-build 6.4.1 or newer is recommended. Older
releases can hang while probing the compiler.

## Nix

`nix/swift-xcodebuild` packages `swift-xcodebuild` together with a setup hook
that replaces `xcbuildHook`. It uses nixpkgs' swift-build and installs products
by kind, with frameworks in `Library/Frameworks`:

```nix
stdenv.mkDerivation {
  # ...
  nativeBuildInputs = [ swift-xcodebuild ];
  swiftXcodebuildFlags = [ "-target" "Syphon" "-configuration" "Release" ];
}
```

## Limitations

- Swift package dependencies of Xcode targets aren't supported yet. Targets
  using them fail with an explanatory error.
- Metal shaders need the Metal toolchain, which ships with Xcode.
