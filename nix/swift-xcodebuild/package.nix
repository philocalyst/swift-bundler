# swift-xcodebuild: build Xcode projects with swift-build, without Xcode.
#
#   swift-xcodebuild = callPackage ./nix/swift-xcodebuild/package.nix { };
#
# Provides the `swift-xcodebuild` command and a setup hook (see
# setup-hook.sh) that replaces xcbuildHook. swift-build runs in-process; it
# comes prebuilt from nixpkgs, patched there to find its tools and resources
# in the store.
#
# The package is built with ./Package.swift rather than swift-xcodebuild's own
# manifest, which also has the Swift Bundler builder (and so Swift Bundler's
# whole dependency graph) and builds swift-build from source. Keep its
# targets in step with that manifest, and regenerate ./generated (and
# ./Package.resolved) when changing dependencies:
#
#   cp nix/swift-xcodebuild/Package.{swift,resolved} swift-xcodebuild/
#   cd swift-xcodebuild
#   nix shell nixpkgs#swift nixpkgs#swiftpm nixpkgs#swiftpm2nix -c sh -c \
#     'swift package resolve && swiftpm2nix'
#   mv Package.resolved ../nix/swift-xcodebuild/
#   rm -r ../nix/swift-xcodebuild/generated && mv nix ../nix/swift-xcodebuild/generated
#   git checkout Package.swift Package.resolved
{
  lib,
  stdenv,
  swift,
  swiftpm,
  swiftpm2nix,
  swiftPackages,
}:

let
  generated = swiftpm2nix.helpers ./generated;
in
stdenv.mkDerivation {
  pname = "swift-xcodebuild";
  version = "0-unstable";

  src = lib.fileset.toSource {
    root = ../../swift-xcodebuild;
    fileset = lib.fileset.difference ../../swift-xcodebuild/Sources ../../swift-xcodebuild/Sources/XcodeProjBuilder;
  };

  postPatch = ''
    cp ${./Package.swift} Package.swift
    cp ${./Package.resolved} Package.resolved
  '';

  __structuredAttrs = true;
  strictDeps = true;

  nativeBuildInputs = [
    swift
    swiftpm
  ];

  # swift-build, and the packages whose modules its own modules import.
  buildInputs = with swiftPackages; [
    swift-argument-parser
    swift-build
    swift-driver
    swift-llbuild
    swift-system
    swift-tools-protocols
    swift-tools-support-core
  ];

  configurePhase = generated.configure;

  swiftpmFlags = [
    "--product"
    "swift-xcodebuild"
  ];

  installPhase = ''
    runHook preInstall

    install -Dm755 "$(swiftpmBinPath)/swift-xcodebuild" "$out/bin/swift-xcodebuild"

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
