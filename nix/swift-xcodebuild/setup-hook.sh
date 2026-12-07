# shellcheck shell=bash
#
# Builds Xcode projects with swift-xcodebuild (swift-build, no Xcode needed) and
# installs their products by kind. A replacement for xcbuildHook that
# understands modern projects (framework bundles, synchronised folders, …).
#
#   nativeBuildInputs = [ swift-xcodebuild ];
#   swiftXcodebuildFlags = [ "-target" "Syphon" "-configuration" "Release" ];
#
# swiftXcodebuildFlags takes xcodebuild-style flags, actions and NAME=value
# build setting overrides. They come after the hook's defaults, so they win.
#
# The install phase copies the built products of the selected targets into
# $out: frameworks to Library/Frameworks, apps to Applications, executables to
# bin, libraries to lib and other bundles to Library/Bundles. Frameworks and
# dynamic libraries get absolute install names so dependents find them.
#
# Set dontUseSwiftXcodebuildBuild / dontUseSwiftXcodebuildInstall to keep your
# own phases.

swiftXcodebuildBuildPhase() {
    runHook preBuild

    local flagsArray=(
        -derivedDataPath "$NIX_BUILD_TOP/swift-xcodebuild/DerivedData"
        -productsPath "$NIX_BUILD_TOP/swift-xcodebuild/Products"
        CODE_SIGNING_ALLOWED=NO
        # Nix packages are per system (and its compiler-rt is single-arch),
        # while Release configurations usually build universal binaries.
        "ARCHS=$(uname -m)"
    )
    if [ "$(uname)" = Darwin ]; then
        # Room for install_name_tool to write store paths into binaries.
        flagsArray+=('OTHER_LDFLAGS=$(inherited) -headerpad_max_install_names')
    fi
    concatTo flagsArray swiftXcodebuildFlags

    echoCmd 'swift-xcodebuild flags' "${flagsArray[@]}"
    # swift-build, like xcodebuild, takes environment variables as build
    # settings. stdenv's LD=ld (the linker) would become Xcode's LD (the
    # linker *driver*, normally clang), which gets driver flags ld rejects.
    env -u LD -u LDPLUSPLUS swift-xcodebuild "${flagsArray[@]}"

    runHook postBuild
}

# Gives a Mach-O dylib (or a framework's binary) its installed path as its id.
_swiftXcodebuildFixId() {
    local binary
    [ "$(uname)" = Darwin ] || return 0
    binary=$(readlink -f "$1")
    # Only dylibs (including framework binaries) have an id. Static archives
    # and static frameworks don't: `otool -D` lists an archive's members, so
    # check the Mach-O file type instead.
    otool -hv "$binary" 2>/dev/null | grep -qw DYLIB || return 0
    install_name_tool -id "$binary" "$binary"
}

swiftXcodebuildInstallPhase() {
    runHook preInstall

    local product name
    for product in "$NIX_BUILD_TOP"/swift-xcodebuild/Products/*; do
        [ -e "$product" ] || continue
        name=${product##*/}
        case "$name" in
            *.framework)
                mkdir -p "$out/Library/Frameworks"
                cp -a "$product" "$out/Library/Frameworks/"
                _swiftXcodebuildFixId "$out/Library/Frameworks/$name/${name%.framework}"
                ;;
            *.app)
                mkdir -p "$out/Applications"
                cp -a "$product" "$out/Applications/"
                ;;
            *.dylib | *.so)
                install -Dm755 "$product" "$out/lib/$name"
                _swiftXcodebuildFixId "$out/lib/$name"
                ;;
            *.a)
                install -Dm644 "$product" "$out/lib/$name"
                ;;
            *.bundle | *.plugin | *.xpc | *.appex | *.kext)
                mkdir -p "$out/Library/Bundles"
                cp -a "$product" "$out/Library/Bundles/"
                ;;
            *)
                if [ -f "$product" ] && [ -x "$product" ]; then
                    install -Dm755 "$product" "$out/bin/$name"
                else
                    mkdir -p "$out/share/${pname:-$name}"
                    cp -a "$product" "$out/share/${pname:-$name}/"
                fi
                ;;
        esac
    done

    runHook postInstall
}

if [ -z "${dontUseSwiftXcodebuildBuild-}" ] && [ -z "${buildPhase-}" ]; then
    buildPhase=swiftXcodebuildBuildPhase
fi

if [ -z "${dontUseSwiftXcodebuildInstall-}" ] && [ -z "${installPhase-}" ]; then
    installPhase=swiftXcodebuildInstallPhase
fi
