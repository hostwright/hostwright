import HostwrightCore

extension ContainerizationHelperCreatePayload {
    // Old helpers must reject this operation instead of silently dropping the mounts.
    var createOperation: ContainerizationHelperOperation {
        volumeMounts.isEmpty ? .create : .createWithVolumes
    }
}

extension ContainerizationHelperDispatcher {
    static func validateCreate(_ payload: ContainerizationHelperCreatePayload, operation: ContainerizationHelperOperation) throws {
        guard operation == payload.createOperation,
              payload.volumeMounts.count <= RuntimeInventoryLimits.maximumMountsPerContainer,
              payload.volumeMounts.isEmpty || payload.runDispatchDeadlineMilliseconds == nil else {
            throw ContainerizationHelperServiceError.invalidPayload
        }
        for mount in payload.volumeMounts {
            try requireText(mount.source)
            try requireText(mount.target)
            guard mount.kind == .volume else { throw ContainerizationHelperServiceError.invalidPayload }
        }
        guard ContainerizationHelperResourceAllocation.isValid(
            cpuCount: payload.cpuCount, memoryBytes: payload.memoryBytes
        ) else {
            throw ContainerizationHelperServiceError.invalidPayload
        }
        try requireText(payload.resourceIdentifier)
        try requireText(payload.image.reference)
        guard HostwrightResourceUUID.isValid(payload.resourceUUID),
              HostwrightResourceUUID.isValid(payload.projectUUID),
              payload.command.count <= RuntimeInventoryLimits.maximumArgumentsPerContainer,
              payload.environment.count <= RuntimeInventoryLimits.maximumEnvironmentEntriesPerContainer,
              payload.labels.count <= RuntimeInventoryLimits.maximumLabelsPerResource,
              payload.networks.count <= RuntimeInventoryLimits.maximumNetworksPerContainer else {
            throw ContainerizationHelperServiceError.invalidPayload
        }
        for item in payload.command {
            try requireText(item)
        }
        for entry in payload.environment {
            try requireText(entry.name)
            try requireText(entry.value)
        }
        for label in payload.labels {
            try requireText(label.key)
            try requireText(label.value)
        }
        var networkIdentifiers = Set<String>()
        for network in payload.networks {
            guard RuntimeNetworkIdentity.isRuntimeIdentifier(
                network.networkRuntimeIdentifier
            ),
            networkIdentifiers.insert(network.networkRuntimeIdentifier).inserted else {
                throw ContainerizationHelperServiceError.invalidPayload
            }
        }
    }
}

extension RuntimeMountReference {
    var isManagedVolumeRequest: Bool {
        kind == .volume && mode == nil && sizeBytes == nil && access != .unknown &&
            source.hasPrefix("/") && target.hasPrefix("/var/lib/") &&
            target.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0")
            }
    }
}
