import HostwrightCore
import HostwrightManifest
import HostwrightNetworking
import HostwrightRuntime

extension ManifestRuntimeMapper {
    public static func map(
        _ manifest: HostwrightManifest,
        policy: PlanningPolicy = .default,
        projectResourceUUID: String? = nil,
        bindMountBaseDirectory: String? = nil,
        unixSocketRootDirectory: String? = nil,
        namedVolumeSources: [String: String] = [:],
        schedulerAdmissionValidated: Bool = false
    ) -> ManifestRuntimeMappingResult {
        mapProject(
            manifest, policy: policy, projectResourceUUID: projectResourceUUID,
            bindMountBaseDirectory: bindMountBaseDirectory, unixSocketRootDirectory: unixSocketRootDirectory,
            namedVolumeSources: namedVolumeSources, schedulerAdmissionValidated: schedulerAdmissionValidated
        )
    }

    static func mapProject(
        _ manifest: HostwrightManifest,
        policy: PlanningPolicy,
        projectResourceUUID: String?,
        bindMountBaseDirectory: String?,
        unixSocketRootDirectory: String?,
        namedVolumeSources: [String: String],
        schedulerAdmissionValidated: Bool,
        selectedReplicas: [String: [Int]]? = nil
    ) -> ManifestRuntimeMappingResult {
        let projectName = manifest.project ?? ""
        let resolvedProjectUUID = projectResourceUUID ??
            HostwrightResourceUUID.legacy(
                kind: "project",
                identifier: "project-\(projectName)"
            )
        let resolvedSocketRoot = unixSocketRootDirectory ??
            (try? HostwrightLocalPathResolver.resolve()
                .layout.publishedSocketDirectory)
        var issues: [PlanIssue] = []

        let networks: [DesiredRuntimeNetwork] = selectedReplicas?.isEmpty == true ? [] : manifest.networks
            .sorted { $0.key < $1.key }
            .compactMap { name, definition in
                map(
                    definition,
                    name: name,
                    projectResourceUUID: resolvedProjectUUID,
                    issues: &issues
                )
            }
        let services = manifest.services
            .sorted { $0.name < $1.name }
            .flatMap { service in
                let indexes = selectedReplicas.map { $0[service.name, default: []] } ??
                    Array(0..<service.replicas)
                return indexes.map { replicaIndex in
                    map(
                        service,
                        replicaIndex: replicaIndex,
                        projectName: projectName,
                        projectResourceUUID: resolvedProjectUUID,
                        networkDefinitions: manifest.networks,
                        policy: policy,
                        bindMountBaseDirectory: bindMountBaseDirectory,
                        unixSocketRootDirectory: resolvedSocketRoot,
                        namedVolumeSources: namedVolumeSources,
                        schedulerAdmissionValidated: schedulerAdmissionValidated,
                        issues: &issues
                    )
                }
            }

        return ManifestRuntimeMappingResult(
            desiredState: DesiredRuntimeState(
                projectName: projectName,
                networks: networks,
                services: services
            ),
            certificates: manifest.certificates,
            ingress: manifest.ingress,
            tunnelDeclarations: manifest.tunnels,
            issues: issues
        )
    }
}
