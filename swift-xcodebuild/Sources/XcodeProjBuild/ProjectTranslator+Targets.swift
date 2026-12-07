#if canImport(XcodeProj)
  import Foundation
  import SwiftBuildPIF
  import XcodeProj

  extension ProjectTranslator {
    // MARK: Targets

    func translate(_ target: PBXTarget) -> (PIF.Target, TranslatedWorkspace.TargetSummary) {
      let guid = loaded.guid(target)
      var dependencies: [PIF.Target.Dependency] = []
      for dependency in target.dependencies {
        if dependency.product != nil {
          diagnose(
            .error,
            "Depends on Swift package product '\(dependency.product?.productName ?? "?")'; Swift packages aren't supported yet",
            target: target
          )
          continue
        }
        guard let dependencyGUID = resolveDependency(dependency) else {
          diagnose(
            .error,
            "Can't resolve dependency '\(dependency.name ?? dependency.uuid)' (not in any loaded project)",
            target: target
          )
          continue
        }
        dependencies.append(
          PIF.Target.Dependency(
            target: dependencyGUID,
            platformFilters: Self.platformFilters(
              dependency.platformFilter,
              dependency.platformFilters
            )
          )
        )
      }

      let kind: PIF.Target.Kind
      var productType: String?
      var productFileName: String?
      switch target {
        case let legacy as PBXLegacyTarget:
          kind = .external(
            toolPath: legacy.buildToolPath ?? "/usr/bin/make",
            arguments: legacy.buildArgumentsString ?? "$(ACTION)",
            workingDirectory: legacy.buildWorkingDirectory ?? "",
            passBuildSettingsInEnvironment: legacy.passBuildSettingsInEnvironment
          )
        case is PBXAggregateTarget:
          kind = .aggregate
        default:
          productType = target.productType?.rawValue
          if productType == nil || productType!.isEmpty {
            diagnose(.error, "Target has no product type", target: target)
            productType = "com.apple.product-type.tool"
          }
          // Xcode derives product references from FULL_PRODUCT_NAME, whatever
          // the project records. CMake records the binary inside a bundle
          // (`Foo.plugin/Contents/MacOS/Foo`), which would make phases that
          // embed the product copy the binary alone.
          productFileName = target.product?.path?
            .split(separator: "/" as Character).first.map(String.init)
          kind = .standard(
            productType: productType!,
            productReference: PIF.Target.ProductReference(
              guid: "\(guid)-product",
              // Derived from build settings when the project doesn't record it.
              name: productFileName ?? "$(FULL_PRODUCT_NAME)"
            )
          )
      }

      var phases = target.buildPhases.compactMap { phase in translate(phase, of: target) }
      if !(target is PBXLegacyTarget) {
        addSynchronizedBuildFiles(to: &phases, target: target, productType: productType)
      }
      if options.metalSources == .copy {
        copyMetalSources(in: &phases, target: target)
      }
      if !options.includeDocumentationCatalogs {
        _ = removeSources(ofType: "folder.documentationcatalog", from: &phases)
      }

      let linkedTargets = phases.flatMap(\.buildFiles).compactMap { file -> PIF.GUID? in
        if case .targetProduct(let guid) = file.reference { return guid }
        return nil
      }

      let pifTarget = PIF.Target(
        guid: guid,
        name: target.name,
        kind: kind,
        buildConfigurations: buildConfigurations(target.buildConfigurationList),
        buildPhases: target is PBXLegacyTarget ? [] : phases,
        buildRules: target.buildRules.map(translate),
        dependencies: dependencies
      )
      let summary = TranslatedWorkspace.TargetSummary(
        guid: guid,
        name: target.name,
        productType: productType,
        productFileName: productFileName,
        dependencies: dependencies.map(\.target) + linkedTargets
      )
      return (pifTarget, summary)
    }

    func resolveDependency(_ dependency: PBXTargetDependency) -> PIF.GUID? {
      if let target = dependency.target {
        return loaded.guid(target)
      }
      guard let proxy = dependency.targetProxy, let remote = Self.remoteID(proxy) else {
        return nil
      }
      return project(containing: proxy)?.guid(remote)
    }

    /// The project a container item proxy points into.
    func project(containing proxy: PBXContainerItemProxy) -> LoadedProject? {
      switch proxy.containerPortal {
        case .project:
          return loaded
        case .fileReference(let reference):
          guard let path = loaded.elementPaths[reference.uuid] else { return nil }
          return projectsByPath[path.standardizedFileURL.path]
        case .unknownObject:
          return nil
      }
    }

    static func remoteID(_ proxy: PBXContainerItemProxy) -> String? {
      switch proxy.remoteGlobalID {
        case .object(let object)?: object.uuid
        case .string(let string)?: string
        case nil: nil
      }
    }

    /// The GUID of the target producing `reference`'s product, if it's a
    /// product (local, or another project's via a reference proxy).
    func producingTarget(of element: PBXFileElement) -> PIF.GUID? {
      if let target = productTargets[element.uuid] {
        return target
      }
      guard let proxy = (element as? PBXReferenceProxy)?.remote,
        let remote = Self.remoteID(proxy),
        let project = project(containing: proxy)
      else { return nil }
      // The remote ID names the product file reference; map it to its target.
      return project.project.targets.first { $0.product?.uuid == remote }.map(project.guid)
    }

    // MARK: Build rules

    func translate(_ rule: PBXBuildRule) -> PIF.BuildRule {
      let input: PIF.BuildRule.Input =
        rule.fileType == "pattern.proxy"
        ? .filePatterns(rule.filePatterns ?? "") : .fileType(rule.fileType)
      let action: PIF.BuildRule.Action =
        rule.compilerSpec == "com.apple.compilers.proxy.script"
        ? .script(
          contents: rule.script ?? "",
          inputFilePaths: rule.inputFiles ?? [],
          inputFileListPaths: [],
          outputFilePaths: rule.outputFiles,
          outputFileListPaths: [],
          outputFilesCompilerFlags: rule.outputFilesCompilerFlags ?? [],
          runOncePerArchitecture: rule.runOncePerArchitecture ?? true
        )
        : .compiler(rule.compilerSpec)
      return PIF.BuildRule(
        guid: loaded.guid(rule),
        name: rule.name ?? "Build rule",
        input: input,
        action: action
      )
    }
  }
#endif
