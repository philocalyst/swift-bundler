#if canImport(XcodeProj)
  import Foundation
  import SwiftBuildPIF
  import XcodeProj

  extension ProjectTranslator {
    // MARK: Group tree

    static func sourceTree(_ tree: PBXSourceTree?) -> PIF.SourceTree {
      switch tree {
        case .group?, .none?, nil: .group
        case .absolute?: .absolute
        case .sourceRoot?: .sourceRoot
        case .buildProductsDir?: .builtProductsDir
        case .sdkRoot?: PIF.SourceTree(rawValue: "SDKROOT")
        case .developerDir?: PIF.SourceTree(rawValue: "DEVELOPER_DIR")
        case .custom(let setting)?: PIF.SourceTree(rawValue: setting)
      }
    }

    func reference(for element: PBXFileElement, parentPath: URL?, inVariantGroup: Bool) -> PIF.Reference? {
      // Products (and proxies for other projects' products) aren't part of
      // the PIF group tree; build files refer to their targets instead.
      if productTargets[element.uuid] != nil || element is PBXReferenceProxy {
        return nil
      }

      let guid = loaded.guid(element)
      let path = loaded.resolve(element, parent: parentPath)
      treeGUIDs.insert(guid)

      switch element {
        case let root as PBXFileSystemSynchronizedRootGroup:
          return .group(synchronizedGroup(root, at: path))

        case let group as PBXGroup:
          let children = group.children.compactMap {
            reference(for: $0, parentPath: path, inVariantGroup: group is PBXVariantGroup)
          }
          let pifGroup = PIF.Group(
            guid: guid,
            // The loader requires a non-empty name, which Xcode doesn't.
            name: group.name ?? group.path ?? "Group",
            path: group.path ?? "",
            sourceTree: Self.sourceTree(group.sourceTree),
            children: children
          )
          switch group {
            case is PBXVariantGroup: return .variantGroup(pifGroup)
            case is XCVersionGroup: return .versionGroup(pifGroup)
            default: return .group(pifGroup)
          }

        case let file as PBXFileReference:
          let filePath = file.path ?? file.name ?? ""
          return .file(
            PIF.FileReference(
              guid: guid,
              name: file.name,
              path: filePath,
              sourceTree: Self.sourceTree(file.sourceTree),
              fileType: pifFileType(Self.xcodeFileType(of: file)),
              // Children of a variant group are its localisations; their
              // names are the region (`en`, `Base`).
              regionVariantName: inVariantGroup ? file.name : nil
            )
          )

        default:
          diagnose(
            .warning,
            "Skipping unsupported file element \(type(of: element)) '\(element.path ?? element.uuid)'"
          )
          return nil
      }
    }

    /// A file reference's Xcode file type, as Xcode resolves it: an explicit
    /// type beats the last known one, and the extension is the fallback.
    static func xcodeFileType(of file: PBXFileReference) -> String {
      file.explicitFileType ?? file.lastKnownFileType
        ?? FileTypes.identifier(forPath: file.path ?? file.name ?? "")
    }

    /// The file type swift-build sees for a reference of Xcode type `type`.
    ///
    /// swift-build picks build rules by file type in every phase, Copy Bundle
    /// Resources included, so a `.metal` file moved there would still be
    /// compiled; as plain text it's copied as is.
    func pifFileType(_ type: String) -> String {
      if options.metalSources == .copy && type == "sourcecode.metal" { return "text" }
      return type
    }

    /// Expands an Xcode 16 synchronised folder into an ordinary group by
    /// reading the directory; targets' build files are synthesised later.
    func synchronizedGroup(_ root: PBXFileSystemSynchronizedRootGroup, at location: URL?) -> PIF.Group {
      var files: [SynchronizedFile] = []
      let explicitFolders = Set(root.explicitFolders ?? [])
      let explicitTypes = root.explicitFileTypes ?? [:]

      func expand(_ directory: URL, relativePath: String) -> [PIF.Reference] {
        let fileManager = FileManager.default
        guard
          let names = try? fileManager.contentsOfDirectory(atPath: directory.path)
        else { return [] }

        return names.sorted().compactMap { name -> PIF.Reference? in
          guard !name.hasPrefix(".") else { return nil }
          let url = directory.appendingPathComponent(name)
          let relative = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
          let guid = loaded.guid("\(root.uuid)/\(relative)")
          treeGUIDs.insert(guid)

          var isDirectory: ObjCBool = false
          fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
          // Symlinked directories are taken as opaque, which also rules out
          // following a link back up the tree forever.
          let isSymlink =
            (try? fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
          if isDirectory.boolValue && !isSymlink && !explicitFolders.contains(relative)
            && !FileTypes.isOpaqueDirectory(name)
          {
            let children = expand(url, relativePath: relative)
            return .group(
              PIF.Group(guid: guid, name: name, path: PIF.literal(name), children: children)
            )
          }

          let fileType =
            explicitTypes[relative]
            ?? FileTypes.identifier(forPath: name, isDirectory: isDirectory.boolValue)
          files.append(SynchronizedFile(relativePath: relative, guid: guid, fileType: fileType))
          return .file(
            PIF.FileReference(guid: guid, path: PIF.literal(name), fileType: pifFileType(fileType))
          )
        }
      }

      let children: [PIF.Reference]
      if let location {
        children = expand(location, relativePath: "")
      } else {
        diagnose(
          .warning,
          "Can't locate synchronized folder '\(root.path ?? root.uuid)'; treating it as empty"
        )
        children = []
      }
      synchronizedFolders[root.uuid] = files
      return PIF.Group(
        guid: loaded.guid(root),
        name: root.name ?? root.path,
        path: root.path ?? "",
        sourceTree: Self.sourceTree(root.sourceTree),
        children: children
      )
    }
  }
#endif
