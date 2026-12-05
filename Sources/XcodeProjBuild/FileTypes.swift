import Foundation

/// Xcode file type identifiers, for files whose type the project doesn't
/// record (notably everything inside file-system-synchronized folders), and the
/// build phase Xcode would put such a file in.
enum FileTypes {
  /// Mirrors Xcode's extension → type table for the types that affect builds.
  /// Anything unknown is `file`, which Xcode (and so we) treat as a resource.
  static func identifier(forPath path: String, isDirectory: Bool = false) -> String {
    let pathExtension = (path as NSString).pathExtension
    if let known = byExtension[pathExtension] ?? byExtension[pathExtension.lowercased()] {
      return known
    }
    return isDirectory ? "folder" : "file"
  }

  private static let byExtension: [String: String] = [
    // Sources
    "swift": "sourcecode.swift",
    "c": "sourcecode.c.c",
    "m": "sourcecode.c.objc",
    "mm": "sourcecode.cpp.objcpp", "M": "sourcecode.cpp.objcpp",
    "cpp": "sourcecode.cpp.cpp", "cp": "sourcecode.cpp.cpp", "cxx": "sourcecode.cpp.cpp",
    "cc": "sourcecode.cpp.cpp", "c++": "sourcecode.cpp.cpp", "C": "sourcecode.cpp.cpp",
    "s": "sourcecode.asm", "S": "sourcecode.asm",
    "metal": "sourcecode.metal",
    "cl": "sourcecode.opencl",
    "d": "sourcecode.dtrace",
    "defs": "sourcecode.mig", "mig": "sourcecode.mig",
    "l": "sourcecode.lex", "lm": "sourcecode.lex", "lpp": "sourcecode.lex",
    "y": "sourcecode.yacc", "ym": "sourcecode.yacc", "ypp": "sourcecode.yacc",
    "iig": "sourcecode.iig",
    "intentdefinition": "file.intentdefinition",
    "xcdatamodeld": "wrapper.xcdatamodeld", "xcdatamodel": "wrapper.xcdatamodel",
    "xcmappingmodel": "wrapper.xcmappingmodel",
    "mlmodel": "file.mlmodel", "mlpackage": "folder.mlpackage",
    "docc": "folder.documentationcatalog",
    "xcstrings": "text.json.xcstrings",
    // Headers
    "h": "sourcecode.c.h", "hh": "sourcecode.cpp.h", "hpp": "sourcecode.cpp.h",
    "hxx": "sourcecode.cpp.h", "pch": "sourcecode.c.h",
    // Linkables
    "framework": "wrapper.framework",
    "xcframework": "wrapper.xcframework",
    "a": "archive.ar",
    "dylib": "compiled.mach-o.dylib",
    "tbd": "sourcecode.text-based-dylib-definition",
    "o": "compiled.mach-o.objfile",
    // Resources and metadata
    "xcassets": "folder.assetcatalog",
    "icon": "folder.iconcomposer.icon",
    "storyboard": "file.storyboard",
    "xib": "file.xib",
    "strings": "text.plist.strings",
    "stringsdict": "text.plist.stringsdict",
    "plist": "text.plist.xml",
    "entitlements": "text.plist.entitlements",
    "xcconfig": "text.xcconfig",
    "modulemap": "sourcecode.module-map",
    "exp": "sourcecode.exports",
    "json": "text.json",
    "png": "image.png", "jpg": "image.jpeg", "jpeg": "image.jpeg", "gif": "image.gif",
    "tiff": "image.tiff", "pdf": "image.pdf", "icns": "image.icns", "svg": "text.svg",
    "rtf": "text.rtf", "html": "text.html", "md": "net.daringfireball.markdown", "txt": "text",
    "bundle": "wrapper.cfbundle",
    "app": "wrapper.application",
    "appex": "wrapper.app-extension",
    "xpc": "wrapper.xpc-service",
    "rkassets": "folder.rkassets",
    "xcprivacy": "text.xml",
  ]

  /// Directories that Xcode treats as a single file rather than a folder to
  /// descend into when synchronising a folder.
  static func isOpaqueDirectory(_ path: String) -> Bool {
    let opaque: Set<String> = [
      "xcassets", "xcdatamodeld", "xcdatamodel", "xcmappingmodel", "framework", "xcframework",
      "bundle", "app", "appex", "xpc", "docc", "mlpackage", "icon", "rkassets", "lproj",
      "playground", "scnassets", "spriteatlas", "xcstickers", "storyboardc", "nib",
    ]
    return opaque.contains((path as NSString).pathExtension)
  }

  /// The phase Xcode adds a synchronised file to by default.
  enum DefaultPhase {
    case sources, headers, frameworks, resources, none
  }

  static func defaultPhase(forFileType type: String) -> DefaultPhase {
    switch type {
      case "sourcecode.c.h", "sourcecode.cpp.h":
        return .headers
      case "sourcecode.module-map", "sourcecode.exports":
        return .none
      case "wrapper.framework", "wrapper.xcframework", "archive.ar", "compiled.mach-o.dylib",
        "compiled.mach-o.objfile", "sourcecode.text-based-dylib-definition":
        return .frameworks
      // String catalogs are compiled as resources, like .strings files.
      case "text.json.xcstrings":
        return .resources
      case "file.intentdefinition", "wrapper.xcdatamodeld", "wrapper.xcdatamodel",
        "wrapper.xcmappingmodel", "file.mlmodel", "folder.mlpackage",
        "folder.documentationcatalog":
        return .sources
      case _ where type.hasPrefix("sourcecode."):
        return .sources
      default:
        return .resources
    }
  }

  /// Files Xcode never copies or compiles when they sit in a synchronised
  /// folder; they're consumed through build settings instead. (A target's
  /// `INFOPLIST_FILE` is too, but that depends on the target's settings.)
  static func isConsumedThroughSettings(fileType: String) -> Bool {
    switch fileType {
      case "sourcecode.module-map", "sourcecode.exports", "text.xcconfig", "text.plist.entitlements":
        return true
      default:
        return false
    }
  }
}
