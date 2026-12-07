#if canImport(XcodeProj)
  import Foundation
  import SwiftBuildPIF
  import XcodeProj

  extension ProjectTranslator {
    // MARK: Synchronised folders

    /// Adds build files for the files of the target's synchronised folders,
    /// mirroring Xcode: each file joins the phase its type implies unless an
    /// exception set excludes it or routes it to a specific phase.
    func addSynchronizedBuildFiles(
      to phases: inout [PIF.BuildPhase],
      target: PBXTarget,
      productType: String?
    ) {
      guard let roots = target.fileSystemSynchronizedGroups, !roots.isEmpty else { return }

      let wantsHeaders = productType.map(Self.productTypesWithHeaders.contains) ?? false
      let wantsResources = productType.map { !Self.productTypesWithoutResources.contains($0) } ?? false
      let infoPlists = (target.buildConfigurationList?.buildConfigurations ?? []).compactMap {
        $0.buildSettings["INFOPLIST_FILE"] as? String
      }

      for root in roots {
        let exceptions = SynchronizedFolderExceptions(root, target: target)
        // The project-relative path of a file in this folder, for comparing
        // against settings like INFOPLIST_FILE.
        let rootPath = root.path.map { $0 + "/" } ?? ""

        for file in synchronizedFolders[root.uuid] ?? [] {
          let path = file.relativePath
          var buildFile = PIF.BuildFile(
            guid: "\(loaded.guid(target))-\(file.guid)",
            reference: .file(file.guid)
          )

          if let route = exceptions.route(for: path) {
            Self.apply(attributes: route.attributes, to: &buildFile)
            if let index = phases.firstIndex(where: { $0.guid == loaded.guid(route.phase) }) {
              phases[index].buildFiles.append(buildFile)
            }
            continue
          }
          guard !exceptions.excludes(path) else { continue }
          guard !FileTypes.isConsumedThroughSettings(fileType: file.fileType) else { continue }
          // The target's Info.plist is processed, not copied as a resource.
          guard !infoPlists.contains(where: { $0.hasSuffix(rootPath + path) }) else { continue }

          Self.apply(attributes: exceptions.attributes[path] ?? [], to: &buildFile)
          if let fileFlags = exceptions.flags[path] { buildFile.additionalCompilerOptions = fileFlags }

          let kind: PIF.BuildPhase.Kind
          switch FileTypes.defaultPhase(forFileType: file.fileType) {
            case .sources: kind = .sources
            case .headers where wantsHeaders:
              buildFile.headerVisibility = exceptions.headerVisibility(of: path)
              kind = .headers
            case .frameworks: kind = .frameworks
            case .resources where wantsResources: kind = .resources
            case .headers, .resources, .none: continue
          }
          phases[synchronizedPhaseIndex(kind, in: &phases, target: target)].buildFiles.append(
            buildFile
          )
        }
      }
    }

    /// The index of the target's phase of the given kind, adding one (in
    /// Xcode's usual order: headers, sources, frameworks, resources) if the
    /// target has none.
    private func synchronizedPhaseIndex(
      _ kind: PIF.BuildPhase.Kind,
      in phases: inout [PIF.BuildPhase],
      target: PBXTarget
    ) -> Int {
      if let index = phases.firstIndex(where: { $0.kind == kind }) {
        return index
      }
      let guid = "\(loaded.guid(target))-synchronized-\(kind.typeIdentifier)"
      let order: [PIF.BuildPhase.Kind] = [.headers, .sources, .frameworks, .resources]
      let rank = order.firstIndex(of: kind) ?? order.count
      let insertion =
        phases.firstIndex { existing in (order.firstIndex(of: existing.kind) ?? -1) > rank }
        ?? phases.count
      phases.insert(PIF.BuildPhase(guid: guid, kind: kind), at: insertion)
      return insertion
    }
  }

  /// A synchronised folder's exception sets, as they apply to one target.
  /// Entries name files or folders (covering their contents), relative to the
  /// folder.
  struct SynchronizedFolderExceptions {
    struct Route {
      var phase: PBXBuildPhase
      var attributes: [String]
    }

    var excluded: Set<String> = []
    var publicHeaders: Set<String> = []
    var privateHeaders: Set<String> = []
    var flags: [String: String] = [:]
    var attributes: [String: [String]] = [:]
    /// Files routed to a specific phase (e.g. "Embed Frameworks").
    var routes: [String: Route] = [:]

    init(_ root: PBXFileSystemSynchronizedRootGroup, target: PBXTarget) {
      for exception in root.exceptions ?? [] {
        switch exception {
          case let set as PBXFileSystemSynchronizedBuildFileExceptionSet where set.target === target:
            excluded.formUnion(set.membershipExceptions ?? [])
            publicHeaders.formUnion(set.publicHeaders ?? [])
            privateHeaders.formUnion(set.privateHeaders ?? [])
            flags.merge(set.additionalCompilerFlagsByRelativePath ?? [:]) { _, new in new }
            attributes.merge(set.attributesByRelativePath ?? [:]) { _, new in new }
          case let set as PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet:
            guard let phase = set.buildPhase, target.buildPhases.contains(where: { $0 === phase }) else {
              continue
            }
            for path in set.membershipExceptions ?? [] {
              routes[path] = Route(
                phase: phase,
                attributes: set.attributesByRelativePath?[path] ?? []
              )
            }
          default:
            continue
        }
      }
    }

    static func covers(_ entry: String, _ path: String) -> Bool {
      path == entry || path.hasPrefix(entry + "/")
    }

    static func matches(_ entries: Set<String>, _ path: String) -> Bool {
      entries.contains { covers($0, path) }
    }

    /// The phase `path` is routed to; the most specific entry wins.
    func route(for path: String) -> Route? {
      routes.keys
        .filter { Self.covers($0, path) }
        .max { $0.count < $1.count }
        .flatMap { routes[$0] }
    }

    func excludes(_ path: String) -> Bool {
      Self.matches(excluded, path)
    }

    func headerVisibility(of path: String) -> PIF.BuildFile.HeaderVisibility? {
      if Self.matches(publicHeaders, path) { return .public }
      if Self.matches(privateHeaders, path) { return .private }
      return nil
    }
  }
#endif
