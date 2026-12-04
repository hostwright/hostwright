import Foundation
import Synchronization
import XCTest
@testable import HostwrightRuntime
@testable import HostwrightState

extension HostwrightStateTests {
    func testClusterOwnershipPlacementBindsOnceAndSurvivesOrdinaryUpdates() throws {
        try withTemporaryStore { store, _ in
            try saveDesiredState(in: store)
            let placement = try ClusterOwnershipPlacement(nodeUUID: UUID(), placementID: UUID(), epoch: 3)

            func record(
                _ placement: ClusterOwnershipPlacement?, observedAt: String,
                id: String = "owner-primary", fencingToken: String? = nil
            ) -> OwnershipRecord {
                OwnershipRecord(
                    id: id, resourceIdentifier: "hostwright-api-local-api-\(id)", resourceType: "container",
                    projectID: projectID, serviceName: "api", runtimeAdapter: "apple-container-cli",
                    createdAt: timestamp, observedAt: observedAt, cleanupEligible: true,
                    metadataJSONRedacted: "{}", fencingToken: fencingToken, clusterPlacement: placement
                )
            }

            let legacy = record(nil, observedAt: timestamp)
            try store.ownership.upsert(legacy)
            XCTAssertNil(try store.ownership.loadAll().first?.clusterPlacement)
            try store.withValidatedConnection { connection in
                try connection.transaction {
                    XCTAssertEqual(try OwnershipRepository.clusterAdoptableContainers(on: connection), [legacy])
                    let stale = record(nil, observedAt: timestamp, fencingToken: UUID().uuidString.lowercased())
                    XCTAssertThrowsError(try placement.bind(to: stale, on: connection)) { error in
                        guard case StateStoreError.invalidRecord(let message) = error else {
                            return XCTFail("Unexpected stale binding error: \(error)")
                        }
                        XCTAssertTrue(message.contains("exact unbound ownership record changed"))
                    }
                }
            }

            try store.ownership.upsert(record(placement, observedAt: "2026-07-01T00:00:01Z"))
            let adoptable = try store.withValidatedConnection(readOnly: true) {
                try OwnershipRepository.clusterAdoptableContainers(on: $0)
            }
            XCTAssertTrue(adoptable.isEmpty)
            try store.ownership.upsert(record(nil, observedAt: "2026-07-01T00:00:02Z"))
            let mismatches = try [
                ClusterOwnershipPlacement(nodeUUID: UUID(), placementID: placement.placementID, epoch: placement.epoch),
                ClusterOwnershipPlacement(nodeUUID: placement.nodeUUID, placementID: UUID(), epoch: placement.epoch),
                ClusterOwnershipPlacement(nodeUUID: placement.nodeUUID, placementID: placement.placementID, epoch: 4)
            ]
            for mismatch in mismatches {
                XCTAssertThrowsError(try store.ownership.upsert(record(mismatch, observedAt: "2026-07-01T00:00:03Z")))
            }
            let loaded = try XCTUnwrap(store.ownership.loadAll().first)
            XCTAssertEqual(loaded.clusterPlacement, placement)
            XCTAssertEqual(loaded.observedAt, "2026-07-01T00:00:02Z")
            XCTAssertEqual(loaded.resourceUUID, legacy.resourceUUID)

            let nextToken = UUID().uuidString.lowercased()
            let advanced = try store.ownership.advanceFencingToken(
                resourceIdentifier: loaded.resourceIdentifier, runtimeAdapter: loaded.runtimeAdapter,
                expectedResourceUUID: loaded.resourceUUID, expectedFencingToken: loaded.fencingToken,
                newFencingToken: nextToken, observedAt: "2026-07-01T00:00:04Z"
            )
            XCTAssertEqual(advanced?.clusterPlacement, placement)
            XCTAssertEqual(advanced?.fencingToken, nextToken)
            XCTAssertNil(try store.ownership.advanceFencingToken(
                resourceIdentifier: loaded.resourceIdentifier, runtimeAdapter: loaded.runtimeAdapter,
                expectedResourceUUID: loaded.resourceUUID, expectedFencingToken: loaded.fencingToken,
                newFencingToken: UUID().uuidString.lowercased(), observedAt: "2026-07-01T00:00:05Z"
            ))

            let candidate = record(placement, observedAt: timestamp, id: "owner-candidate")
            try store.ownership.upsert(candidate)
            XCTAssertNotEqual(candidate.resourceUUID, loaded.resourceUUID)
            let projectUUID = try XCTUnwrap(loaded.projectResourceUUID.flatMap(UUID.init(uuidString:)))
            let owned = try store.ownership.clusterContainers(projectUUID: projectUUID, nodeUUID: placement.nodeUUID)
            XCTAssertEqual(Set(owned.map(\.resourceUUID)), Set([loaded.resourceUUID, candidate.resourceUUID]))
            XCTAssertTrue(try store.ownership.clusterContainers(projectUUID: projectUUID, nodeUUID: UUID()).isEmpty)
            XCTAssertTrue(try store.ownership.clusterContainers(projectUUID: UUID(), nodeUUID: placement.nodeUUID).isEmpty)
        }
    }

    func testClusterPlacementIDBindsEveryReplicaCoordinate() throws {
        let project = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000020"))
        let node = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000049"))
        let id = ClusterOwnershipPlacement.identifier(projectUUID: project, service: "api", replicaIndex: 1, nodeUUID: node, epoch: 3)
        XCTAssertEqual(id, "7f115e9a-33a7-809e-9cf4-f434fe0eb96f")
        XCTAssertNotEqual(id, ClusterOwnershipPlacement.identifier(projectUUID: node, service: "api", replicaIndex: 1, nodeUUID: node, epoch: 3))
        XCTAssertNotEqual(id, ClusterOwnershipPlacement.identifier(projectUUID: project, service: "web", replicaIndex: 1, nodeUUID: node, epoch: 3))
        XCTAssertNotEqual(id, ClusterOwnershipPlacement.identifier(projectUUID: project, service: "api", replicaIndex: 0, nodeUUID: node, epoch: 3))
        XCTAssertNotEqual(id, ClusterOwnershipPlacement.identifier(projectUUID: project, service: "api", replicaIndex: 1, nodeUUID: project, epoch: 3))
        XCTAssertNotEqual(id, ClusterOwnershipPlacement.identifier(projectUUID: project, service: "api", replicaIndex: 1, nodeUUID: node, epoch: 4))
        XCTAssertThrowsError(try ClusterOwnershipPlacement(nodeUUID: node, placementID: project, epoch: 0))
    }

    func testOwnershipRecordsPersistWithoutCleanupBehavior() throws {
        try withTemporaryStore { store, _ in
            try saveDesiredState(in: store)
            try store.ownership.upsert(
                OwnershipRecord(
                    id: "owner-1",
                    resourceIdentifier: "apple-container://api-local/api",
                    resourceType: "container",
                    projectID: projectID,
                    serviceName: "api",
                    runtimeAdapter: "apple-container-cli",
                    createdAt: timestamp,
                    observedAt: timestamp,
                    cleanupEligible: false,
                    metadataJSONRedacted: #"{"token":"\#(fakeSecret)"}"#
                )
            )

            let ownership = try store.ownership.loadAll()
            XCTAssertEqual(ownership.count, 1)
            XCTAssertFalse(ownership[0].cleanupEligible)
            XCTAssertFalse(ownership[0].metadataJSONRedacted.contains(fakeSecret))
            XCTAssertTrue(StateJSON.isObject(ownership[0].metadataJSONRedacted))
        }
    }

    func testOwnershipHintsReturnOnlyCanonicalSupportedContainerRows() throws {
        try withTemporaryStore { store, _ in
            try saveDesiredState(in: store)
            let identity = RuntimeServiceIdentity(projectName: "api-local", serviceName: "api")
            let records = [
                OwnershipRecord(
                    id: "legacy",
                    resourceIdentifier: identity.legacyManagedResourceIdentifier,
                    resourceType: "container",
                    projectID: projectID,
                    serviceName: "api",
                    runtimeAdapter: "AppleContainerApplyAdapter",
                    createdAt: timestamp,
                    observedAt: timestamp,
                    cleanupEligible: true,
                    metadataJSONRedacted: "{}",
                    identityVersion: 1
                ),
                OwnershipRecord(
                    id: "current",
                    resourceIdentifier: identity.managedResourceIdentifier,
                    resourceType: "container",
                    projectID: projectID,
                    serviceName: "api",
                    runtimeAdapter: "AppleContainerApplyAdapter",
                    createdAt: timestamp,
                    observedAt: timestamp,
                    cleanupEligible: true,
                    metadataJSONRedacted: "{}",
                    identityVersion: 2
                ),
                OwnershipRecord(
                    id: "other-adapter",
                    resourceIdentifier: "hostwright-api-local-other",
                    resourceType: "container",
                    projectID: projectID,
                    serviceName: "other",
                    runtimeAdapter: "other",
                    createdAt: timestamp,
                    observedAt: timestamp,
                    cleanupEligible: true,
                    metadataJSONRedacted: "{}"
                )
            ]
            for record in records {
                try store.ownership.upsert(record)
            }

            let hints = try store.ownership.runtimeHints(projectID: projectID, projectName: "api-local")
            XCTAssertEqual(hints.map(\.resourceIdentifier), [identity.legacyManagedResourceIdentifier, identity.managedResourceIdentifier].sorted())
            XCTAssertEqual(Set(hints.map(\.identityVersion)), Set([1, 2]))
        }
    }

    func testOwnershipHintsPreserveExactPrimaryAndReplicaLifecycleIdentities() throws {
        try withTemporaryStore { store, _ in
            try saveDesiredState(in: store)
            let primary = RuntimeServiceIdentity(
                projectName: "api-local",
                serviceName: "api"
            )
            let replica = RuntimeServiceIdentity(
                projectName: "api-local",
                serviceName: "api",
                instanceName: "replica-1"
            )
            let mismatchedReplica = RuntimeServiceIdentity(
                projectName: "api-local",
                serviceName: "api",
                instanceName: "replica-2"
            )
            let records = [
                OwnershipRecord(
                    id: "primary",
                    resourceIdentifier: primary.managedResourceIdentifier,
                    resourceType: "container",
                    projectID: projectID,
                    serviceName: "api",
                    runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
                    createdAt: timestamp,
                    observedAt: timestamp,
                    cleanupEligible: true,
                    metadataJSONRedacted: lifecycleOwnershipMetadata(for: primary),
                    identityVersion: RuntimeManagedResourceIdentity.currentVersion
                ),
                OwnershipRecord(
                    id: "replica",
                    resourceIdentifier: replica.managedResourceIdentifier,
                    resourceType: "container",
                    projectID: projectID,
                    serviceName: "api",
                    runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
                    createdAt: timestamp,
                    observedAt: timestamp,
                    cleanupEligible: true,
                    metadataJSONRedacted: lifecycleOwnershipMetadata(for: replica),
                    identityVersion: RuntimeManagedResourceIdentity.currentVersion
                ),
                OwnershipRecord(
                    id: "mismatched-replica",
                    resourceIdentifier: mismatchedReplica.managedResourceIdentifier,
                    resourceType: "container",
                    projectID: projectID,
                    serviceName: "api",
                    runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
                    createdAt: timestamp,
                    observedAt: timestamp,
                    cleanupEligible: true,
                    metadataJSONRedacted: lifecycleOwnershipMetadata(for: replica),
                    identityVersion: RuntimeManagedResourceIdentity.currentVersion
                )
            ]
            for record in records {
                try store.ownership.upsert(record)
            }

            let hints = try store.ownership.runtimeHints(
                projectID: projectID,
                projectName: "api-local"
            )

            let identitiesByResource = Dictionary(
                uniqueKeysWithValues: hints.map {
                    ($0.resourceIdentifier, $0.identity)
                }
            )
            XCTAssertEqual(
                identitiesByResource,
                [
                    primary.managedResourceIdentifier: primary,
                    replica.managedResourceIdentifier: replica
                ]
            )
        }
    }
}
