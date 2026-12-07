import Foundation
@testable import HostwrightCLI
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState
import Synchronization
import XCTest

final class ClusterAssignedLiveReadinessTests: XCTestCase {
    func testReadinessRequiresFreshConsecutiveSuccessesAndExactEndpointOwnership() async throws {
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "web")
        let generation = UUID().uuidString.lowercased()
        let identifier = identity.managedResourceIdentifier
        let owner = OwnershipRecord(
            id: identifier, resourceIdentifier: identifier, resourceType: "container",
            projectID: "project-demo", serviceName: "web", runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
            createdAt: "2026-12-02T00:00:00Z", observedAt: "2026-12-02T00:00:00Z", cleanupEligible: true,
            metadataJSONRedacted: "{}", identityVersion: RuntimeManagedResourceIdentity.currentVersion, fencingToken: generation
        )
        let binding = try LifecycleResourceBinding(record: owner, identity: identity, providerID: .appleContainerCLI)
        let desired = DesiredRuntimeService(
            identity: identity, image: "registry.example/web:latest",
            ports: [.init(hostPort: 18080, containerPort: 8080, bindAddress: "127.0.0.1")],
            probes: .init(readiness: .init(
                action: .tcp(.init(port: 8080)), intervalSeconds: 1, timeoutSeconds: 1, successThreshold: 2
            ))
        )
        let capability = lifecycleLiveCapability(build: "25F90")
        func context(port: Int, proof: RuntimeInventoryOwnershipEvidence?, createdAt: String? = "2026-12-02T00:00:00Z") -> ClusterAssignedReadinessProbeContext {
            .init(
                groupID: "group", owner: owner, desired: desired,
                native: .init(
                    runtimeID: identifier, name: identifier, imageReference: desired.image, lifecycle: .running,
                    health: .init(availability: .unsupported), labels: [], ownership: proof,
                    timestamps: createdAt.flatMap { RuntimeContainerTimestamps(createdAt: $0) },
                    initConfiguration: .init(executable: "/bin/service", arguments: [], environment: []),
                    ports: [.init(hostAddress: "127.0.0.1", hostPort: port, containerPort: 8080, protocolName: .tcp)],
                    mounts: [], networks: [], services: []
                ),
                capability: capability
            )
        }
        let currentTime = Mutex<Int64>(1_000)
        let reports = Mutex<[RuntimeProbeAttemptOutcome]>([.succeeded, .succeeded, .failed, .succeeded, .succeeded, .succeeded, .succeeded])
        let database = FileManager.default.temporaryDirectory.appendingPathComponent("hw-readiness-\(UUID()).sqlite")
        let sampler = ClusterAssignedLiveReadiness(
            store: SQLiteStateStore(path: database.path), nowMilliseconds: { currentTime.withLock { $0 } }
        ) { checked, _, request in
            XCTAssertEqual(checked.resourceUUID, owner.resourceUUID)
            XCTAssertEqual(request.resourceIdentifier, identifier)
            XCTAssertEqual(request.kind, .readiness)
            return RuntimeProbeAttemptResult(
                outcome: reports.withLock { $0.removeFirst() }, completedAtMilliseconds: currentTime.withLock { $0 }
            )
        }
        let missing = try await sampler.sample(context(port: 18080, proof: nil))
        let collision = try await sampler.sample(context(port: 18081, proof: binding.ownershipEvidence))
        let unverifiedInstance = try await sampler.sample(context(port: 18080, proof: binding.ownershipEvidence, createdAt: nil))
        XCTAssertFalse(missing)
        XCTAssertFalse(collision)
        XCTAssertFalse(unverifiedInstance)
        XCTAssertEqual(reports.withLock { $0.count }, 7)

        let exact = context(port: 18080, proof: binding.ownershipEvidence)
        let first = try await sampler.sample(exact)
        let rapidRetry = try await sampler.sample(exact)
        XCTAssertFalse(first)
        XCTAssertFalse(rapidRetry)
        XCTAssertEqual(reports.withLock { $0.count }, 6)

        let expected = [true, false, false, true]
        for ready in expected {
            currentTime.withLock { $0 += 1_000 }
            let observed = try await sampler.sample(exact)
            XCTAssertEqual(observed, ready)
        }
        let replacement = context(port: 18080, proof: binding.ownershipEvidence, createdAt: "2026-12-02T00:00:01Z")
        let replacementFirst = try await sampler.sample(replacement)
        XCTAssertFalse(replacementFirst)
        currentTime.withLock { $0 += 1_000 }
        let replacementSecond = try await sampler.sample(replacement)
        XCTAssertTrue(replacementSecond)
        XCTAssertEqual(reports.withLock { $0.count }, 0)
    }
}
