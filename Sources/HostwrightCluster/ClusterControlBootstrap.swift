import Foundation
import HostwrightCore
import HostwrightState
@preconcurrency import Security

/// Initializes the cluster authority in the daemon process that owns the control identity.
package struct ClusterControlBootstrap: @unchecked Sendable {
    private let store: SQLiteStateStore
    private let keychain: SecKeychain?

    package init(store: SQLiteStateStore) {
        self.store = store
        keychain = nil
    }

    package init(store: SQLiteStateStore, keychain: SecKeychain) {
        self.store = store
        self.keychain = keychain
    }

    package func initialize() throws -> ClusterControlIdentity {
        var lifecycle: ClusterCertificateLifecycle?
        func credentials() throws -> ClusterCertificateLifecycle {
            if let lifecycle { return lifecycle }
            let directory = try ClusterCertificateLifecycle.controlMetadataDirectory(for: store.configuration)
            let opened: ClusterCertificateLifecycle
            if let keychain {
                opened = try ClusterCertificateLifecycle(metadataDirectory: directory, keychain: keychain)
            } else {
                opened = try ClusterCertificateLifecycle(metadataDirectory: directory)
            }
            lifecycle = opened
            return opened
        }

        return try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: HostwrightIdentity.version,
            hasPersistedCredentials: { try credentials().hasPersistedState() },
            recover: { clusterUUID, nodeUUID in
                try credentials().recoverControlIdentity(
                    clusterID: ClusterID(uuid: clusterUUID), nodeID: ClusterNodeID(uuid: nodeUUID)
                ).map(Self.certificate(from:))
            },
            create: { clusterUUID, nodeUUID in
                try Self.certificate(from: credentials().bootstrap(
                    clusterID: ClusterID(uuid: clusterUUID),
                    nodeID: ClusterNodeID(uuid: nodeUUID),
                    roles: [.nodeAgentClient],
                    leafValidity: 7 * 24 * 60 * 60
                ))
            }
        )
    }

    private static func certificate(
        from metadata: ClusterCertificateLifecycleMetadata
    ) throws -> ClusterControlCertificate {
        guard let cluster = UUID(uuidString: metadata.clusterID.rawValue),
              let node = UUID(uuidString: metadata.nodeID.rawValue),
              let generation = Int64(exactly: metadata.currentGeneration.value),
              let active = metadata.generations.first(where: { $0.generation == metadata.currentGeneration }),
              active.leaves.contains(where: { $0.identity.role == .nodeAgentClient }) else {
            throw ClusterIdentityBootstrapError.invalidCredential
        }
        return try ClusterControlCertificate(
            clusterUUID: cluster,
            nodeUUID: node,
            generation: generation,
            authorityDER: active.authority.authority.certificateDER
        )
    }
}

extension ClusterCertificateLifecycle {
    package static func controlMetadataDirectory(for configuration: StateStoreConfiguration) throws -> URL {
        let paths = try configuration.maintenancePaths()
        return URL(fileURLWithPath: paths.accessLockPath + ".cluster-identity", isDirectory: true)
    }
}
