# swift-xcodebuild: build Xcode projects with swift-build, without Xcode.
#
#   swift-xcodebuild = callPackage ./nix/swift-xcodebuild/package.nix { };
#
# Provides the `swift-xcodebuild` command and a setup hook (see
# setup-hook.sh) that replaces xcbuildHook. swift-build itself comes from
# nixpkgs (it's patched there to find tools in the store), so the tool is
# wrapped to use that `swbuild` and never builds its own.
#
# Only SwiftPM resolution needs the whole Swift Bundler dependency graph;
# just swift-xcodebuild's own modules (and XcodeProj, PathKit, AEXML and
# swift-argument-parser) are compiled. Regenerate ./generated after changing
# Package.resolved:
#
#   nix shell nixpkgs#swift nixpkgs#swiftpm nixpkgs#swiftpm2nix -c sh -c \
#     'swift package resolve && swiftpm2nix'
#   mv nix/default.nix nix/workspace-state.json nix/swift-xcodebuild/generated/
{
  lib,
  stdenv,
  swift,
  swiftpm,
  swiftpm2nix,
  swiftPackages,
  makeBinaryWrapper,
  # Releases before 6.4.1 deadlock while probing clang
  # (swiftlang/swift-build#1315).
  swift-build ? swiftPackages.swift-build,
}:

let
  generated = swiftpm2nix.helpers ./generated;
in
lib.warnIf (lib.versionOlder swift-build.version "6.4.1")
  "swift-xcodebuild: swift-build ${swift-build.version} can hang while probing clang; use 6.4.1 or newer"
  stdenv.mkDerivation
{
  pname = "swift-xcodebuild";
  version = "0-unstable";

  src = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../Package.swift
      ../../Package.resolved
      # SwiftPM checks that every target has sources, even ones not built
      ../../Sources
      ../../Plugins
      ../../Tests
    ];
  };

  __structuredAttrs = true;
  strictDeps = true;

  nativeBuildInputs = [
    swift
    swiftpm
    makeBinaryWrapper
  ];

  configurePhase = generated.configure;

  # Skip the swift-syntax based schema generator.
  env.SBUN_NO_SCHEMA_GEN = "1";

  swiftpmFlags = [
    "--product"
    "swift-xcodebuild"
  ];

  installPhase = ''
    runHook preInstall

    install -Dm755 "$(swiftpmBinPath)/swift-xcodebuild" "$out/bin/swift-xcodebuild"
    wrapProgram "$out/bin/swift-xcodebuild" \
      --set-default SWBUILD ${lib.getExe' swift-build "swbuild"}

    runHook postInstall
  '';

  setupHook = ./setup-hook.sh;

  meta = {
    description = "Build Xcode projects and workspaces with swift-build, without Xcode";
    homepage = "https://github.com/moreSwift/swift-bundler";
    license = lib.licenses.asl20;
    mainProgram = "swift-xcodebuild";
    platforms = lib.platforms.darwin ++ lib.platforms.linux;
  };
}
