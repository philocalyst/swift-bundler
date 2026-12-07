#if canImport(XcodeProj)
  import Foundation
  import PathKit
  import SwiftBuildPIF
  import XcodeProj

  /// An `.xcodeproj` loaded for translation, with the absolute location of
  /// every file element whose location doesn't depend on build settings.
  final class LoadedProject {
    let url: URL
    let xcodeproj: XcodeProj
    let project: PBXProject
    /// Prefix that makes this project's object IDs workspace-unique GUIDs.
    let key: String
    /// `SRCROOT`: the project's directory plus `projectDirPath`.
    let sourceRoot: URL
    /// Absolute paths of file elements, by object UUID.
    private(set) var elementPaths: [String: URL] = [:]
    /// Xcode 26's `dstSubfolder` of Copy Files phases, by object UUID. The
    /// pinned XcodeProj only reads the older `dstSubfolderSpec`.
    let copyFilesDestinations: [String: String]

    init(url: URL) throws(TranslationError) {
      self.url = url.standardizedFileURL
      do {
        xcodeproj = try XcodeProj(path: Path(self.url.path))
      } catch {
        throw .failedToLoad(url, error)
      }
      guard let project = xcodeproj.pbxproj.rootObject ?? xcodeproj.pbxproj.projects.first else {
        throw .failedToLoad(url, LoadError.noProjectObject)
      }
      self.project = project
      key = "P" + PIF.stableHash(self.url.path).prefix(8)
      copyFilesDestinations = Self.copyFilesDestinations(
        in: self.url.appendingPathComponent("project.pbxproj")
      )
      let directory = self.url.deletingLastPathComponent()
      sourceRoot =
        project.projectDirPath.isEmpty
        ? directory : URL(fileURLWithPath: project.projectDirPath, relativeTo: directory).standardizedFileURL
      guard let mainGroup = project.mainGroup else {
        throw .missingMainGroup(url)
      }
      recordPaths(of: mainGroup, parent: sourceRoot)
    }

    /// The `dstSubfolder` values in a `project.pbxproj`, read from the raw
    /// property list. Projects that don't use the key aren't parsed twice.
    static func copyFilesDestinations(in pbxproj: URL) -> [String: String] {
      guard let data = try? Data(contentsOf: pbxproj),
        String(decoding: data, as: UTF8.self).contains("dstSubfolder =")
      else { return [:] }
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
      guard let objects = (plist as? [String: Any])?["objects"] as? [String: Any] else { return [:] }
      return objects.compactMapValues { object in
        (object as? [String: Any])?["dstSubfolder"] as? String
      }
    }

    enum LoadError: Error, CustomStringConvertible {
      case noProjectObject
      var description: String { "the project file contains no PBXProject" }
    }

    func guid(_ object: PBXObject) -> PIF.GUID { guid(object.uuid) }
    func guid(_ uuid: String) -> PIF.GUID { "\(key)-\(uuid)" }

    /// Where `element` lives, given its parent group's location.
    func resolve(_ element: PBXFileElement, parent: URL?) -> URL? {
      let path = element.path ?? ""
      switch element.sourceTree {
        case .group?, nil:
          guard let parent else { return nil }
          return path.isEmpty ? parent : parent.appendingPathComponent(path).standardizedFileURL
        case .sourceRoot?:
          return path.isEmpty ? sourceRoot : sourceRoot.appendingPathComponent(path).standardizedFileURL
        case .absolute?:
          return URL(fileURLWithPath: path).standardizedFileURL
        default:
          // BUILT_PRODUCTS_DIR, SDKROOT etc. are only known at build time.
          return path.hasPrefix("/") ? URL(fileURLWithPath: path) : nil
      }
    }

    private func recordPaths(of element: PBXFileElement, parent: URL?) {
      let location = resolve(element, parent: parent)
      if let location { elementPaths[element.uuid] = location }
      if let group = element as? PBXGroup {
        for child in group.children {
          recordPaths(of: child, parent: location)
        }
      }
    }

    /// Projects referenced from this one (`projectReferences`).
    var referencedProjects: [URL] {
      project.projects.compactMap { reference in
        reference["ProjectRef"].flatMap { elementPaths[$0.uuid] }
      }
    }
  }

  /// Loads every project in a container: a lone project or a workspace's
  /// projects, plus (transitively) the projects they reference.
  struct XcodeContainer {
    var name: String
    /// The path the PIF workspace is identified by.
    var path: String
    /// The `.xcworkspace`, if the container is one.
    var workspace: URL?
    var projects: [LoadedProject]

    static func load(_ container: URL) throws(TranslationError) -> XcodeContainer {
      let container = container.standardizedFileURL
      let name = container.deletingPathExtension().lastPathComponent
      let roots: [URL]
      let path: String
      let workspace: URL?
      switch container.pathExtension {
        case "xcodeproj":
          roots = [container]
          path = container.appendingPathComponent("project.xcworkspace").path
          workspace = nil
        case "xcworkspace":
          roots = try workspaceProjects(container)
          path = container.path
          workspace = container
        default:
          throw .unsupportedContainer(container)
      }

      var projects: [LoadedProject] = []
      var seen: Set<String> = []
      var queue = roots
      while !queue.isEmpty {
        let url = queue.removeFirst().standardizedFileURL
        guard seen.insert(url.path).inserted else { continue }
        let project = try LoadedProject(url: url)
        projects.append(project)
        queue.append(contentsOf: project.referencedProjects)
      }
      guard !projects.isEmpty else {
        throw .noProjects(container)
      }
      return XcodeContainer(name: name, path: path, workspace: workspace, projects: projects)
    }

    /// The `.xcodeproj`s listed in a workspace, resolving group-relative
    /// locations through nested workspace groups.
    static func workspaceProjects(_ workspace: URL) throws(TranslationError) -> [URL] {
      let data: XCWorkspace
      do {
        data = try XCWorkspace(path: Path(workspace.path))
      } catch {
        throw .failedToLoad(workspace, error)
      }
      let containerDirectory = workspace.deletingLastPathComponent()

      func location(_ type: XCWorkspaceDataElementLocationType, parent: URL) -> URL? {
        switch type {
          case .absolute(let path): URL(fileURLWithPath: path)
          case .container(let path): containerDirectory.appendingPathComponent(path)
          case .group(let path): parent.appendingPathComponent(path)
          case .current(let path): containerDirectory.appendingPathComponent(path)
          default: nil
        }
      }

      func projects(in elements: [XCWorkspaceDataElement], parent: URL) -> [URL] {
        elements.flatMap { element -> [URL] in
          switch element {
            case .file(let file):
              guard let url = location(file.location, parent: parent), url.pathExtension == "xcodeproj" else {
                return []
              }
              return [url]
            case .group(let group):
              let directory = location(group.location, parent: parent) ?? parent
              return projects(in: group.children, parent: directory)
          }
        }
      }

      return projects(in: data.data.children, parent: containerDirectory)
    }
  }
#endif
