import Darwin
import Foundation
import Network
import Synchronization
import XCTest

import HostwrightCLI
@testable import HostwrightCluster
import HostwrightClusterTestSupport
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightHealth
import HostwrightManifest
import HostwrightObservability
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
@testable import HostwrightDaemon
import HostwrightPolicy
@testable import HostwrightState

final class DaemonClusterMeasuredRosterTests: XCTestCase {
    func testRestoredControlStoresAnAheadWorkersInventoryWithoutRestoringRevokedSecretGrants() async throws {
        try await checkRestoredControlInventory(revokeOnAudit: false)
    }

    func testRestoredControlCannotReceiveInventoryAfterRevocationDuringAudit() async throws {
        try await checkRestoredControlInventory(revokeOnAudit: true)
    }

    private func checkRestoredControlInventory(revokeOnAudit: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-restore-inventory-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: control, count: 2)
        try await workers[0].collectRestoreInventory(
            controlStore: control, workerStore: worker, offline: workers[1], revokeOnAudit: revokeOnAudit
        )
    }

    func testMeasuredTransportReleasesWorkerRelayBeforeReturningOrRethrowing() async throws {
        enum Probe: Error { case stop }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-relay-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let worker = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try worker.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control)
        for shouldThrow in [false, true] {
            let releases = Mutex(0)
            do {
                try await fixture.withTransport(workerStore: worker, registerWorkerRelay: { _, _, requireLive in
                    try requireLive()
                    return {
                        // Model a slow relay unregister that outlives native port release.
                        Thread.sleep(forTimeInterval: 0.1)
                        releases.withLock { $0 += 1 }
                    }
                }) { session, timeout, _, _ in
                    _ = try await session.readCompatibleCapacity(timeout: timeout)
                    XCTAssertEqual(releases.withLock { $0 }, 0)
                    if shouldThrow { throw Probe.stop }
                }
                XCTAssertFalse(shouldThrow)
            } catch Probe.stop {
                XCTAssertTrue(shouldThrow)
            }
            XCTAssertEqual(releases.withLock { $0 }, 1)
        }
    }

    func testAuthenticatedWorkerMeasurementReachesAuthorizedShowAndList() async throws {
        let requestedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hw-502-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: requestedRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: requestedRoot) }
        let canonicalRoot = try XCTUnwrap(realpath(requestedRoot.path, nil))
        defer { free(canonicalRoot) }
        let root = URL(fileURLWithPath: String(cString: canonicalRoot), isDirectory: true)
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: controlStore)
        let roster = ClusterNodeRepository(store: controlStore)
        let cli = try MeasuredRosterControlCLI(store: controlStore, roster: roster)
        let show = ["node", "show", fixture.workerID.uuidString.lowercased(), "--json"]

        let unreported = try await cli.run(show, as: Show.self).node
        XCTAssertEqual(unreported.nodeUUID, fixture.workerID)
        XCTAssertEqual(unreported.capacityStatus, "unavailable")
        XCTAssertNil(unreported.capacity)
        XCTAssertNil(unreported.productVersion)
        XCTAssertFalse(unreported.requiresReauthorization)
        XCTAssertNil(unreported.revokedAtMilliseconds)

        try ClusterControlCapacitySampler(store: controlStore).sample()
        let received = try await fixture.ingestMeasurement(from: workerStore, into: controlStore)
        XCTAssertEqual(received.capacity.nodeID, fixture.workerID)
        XCTAssertEqual(received.pressure.nodeID, fixture.workerID)
        XCTAssertGreaterThan(received.capacity.capacity["cpu"], 0)
        XCTAssertGreaterThan(received.capacity.capacity["memory"], 0)
        XCTAssertEqual(try workerStore.schedulerAdmissions.nodeCapacity(nodeID: fixture.workerID), received.capacity)
        XCTAssertEqual(try workerStore.schedulerAdmissions.hostPressure(nodeID: fixture.workerID), received.pressure)

        let shown = try await cli.run(show, as: Show.self).node
        XCTAssertEqual(shown.nodeUUID, fixture.workerID)
        XCTAssertEqual(shown.capacityStatus, "current")
        XCTAssertEqual(shown.capacity, received)
        XCTAssertEqual(shown.productVersion, HostwrightIdentity.version)
        let listed = try await cli.run(["node", "list", "--json"], as: List.self).nodes
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed.first { $0.nodeUUID == fixture.workerID }, shown)
        let status = try await cli.run(["status", "--cluster", "--json"], as: List.self)
        XCTAssertEqual(status.nodes.map(\.nodeUUID), listed.map(\.nodeUUID))
        let after = try XCTUnwrap(listed.first?.name)
        let later = try await cli.run(["status", "--cluster", "--after", after, "--json"], as: List.self)
        XCTAssertEqual(later.nodes.map(\.nodeUUID), listed.dropFirst().map(\.nodeUUID))
        let control = try XCTUnwrap(listed.first { $0.nodeUUID == fixture.authority.controlNodeUUID })
        XCTAssertEqual(control.productVersion, HostwrightIdentity.version)
        XCTAssertFalse(control.requiresReauthorization)
        XCTAssertNil(control.revokedAtMilliseconds)
        XCTAssertEqual(control.capacityStatus, "current")
        XCTAssertEqual(control.capacity?.capacity.nodeID, fixture.authority.controlNodeUUID)
        XCTAssertEqual(control.capacity?.pressure.nodeID, fixture.authority.controlNodeUUID)

        let receipt = try XCTUnwrap(shown.capacityReceivedAtMilliseconds)
        let stale = try XCTUnwrap(roster.load(
            nameOrUUID: fixture.workerID.uuidString,
            now: Date(timeIntervalSince1970: Double(receipt) / 1_000 + 31)
        ))
        XCTAssertEqual(stale.capacityStatus, .stale)
        XCTAssertEqual(stale.capacity, received)

        let removals = ClusterWorkerRemovalRepository(store: controlStore)
        let removal = try removals.revokeWorker(fixture.workerID, authority: fixture.authority, operationUUID: UUID())
        let revoked = try await cli.run(["status", "--cluster", "--json"], as: List.self)
        let worker = try XCTUnwrap(revoked.nodes.first { $0.nodeUUID == fixture.workerID })
        XCTAssertEqual(worker.revokedAtMilliseconds, removal.revokedAtMilliseconds)
        XCTAssertNotEqual(worker.capacityStatus, "current")
    }

    func testNativePlanSliceRequiresTheAuthenticatedWorkerAndMatchingRelease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-plan-wire-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: controlStore)
        let result = String(repeating: "e", count: 64)
        let seen = Mutex<[UUID]>([])
        let confirmed = Mutex<[UUID]>([])
        let validator = Mutex<(@Sendable () throws -> Void)?>(nil)
        let delivered = Mutex<[ClusterDependencyFact]>([])
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: UUID(), generation: 7, fencingToken: UUID(),
            manifestSHA256: String(repeating: "a", count: 64), placementMapSHA256: String(repeating: "b", count: 64),
            nodePlanSHA256: String(repeating: "c", count: 64)
        )
        let operation = UUID()
        let control = fixture.authority.controlNodeUUID
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: binding.projectUUID, generation: binding.generation, fencingToken: binding.fencingToken,
            inputs: ClusterAssignmentRecoveryInputs(
                canonicalManifest: "version: 3\nproject: demo\n",
                canonicalPlacementMapJSON: "{\"replicas\":[]}"
            )
        )
        let target = try ClusterDependencyTarget(
            projectUUID: binding.projectUUID, nodeUUID: control, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: 2
        )
        let ready = ClusterDependencyFact(
            clusterOperationUUID: operation, target: target, sequence: 1, state: .ready,
            observedAtMilliseconds: 1, resourceUUID: UUID(), restartVerified: nil
        )
        let localTarget = try ClusterDependencyTarget(
            projectUUID: binding.projectUUID, nodeUUID: fixture.workerID, placementID: UUID(),
            placementEpoch: 1, assignmentGeneration: binding.generation
        )
        let localReady = ClusterDependencyFact(
            clusterOperationUUID: operation, target: localTarget, sequence: 42, state: .ready,
            observedAtMilliseconds: 2, resourceUUID: UUID(), restartVerified: nil
        )
        func request(node: UUID, release: String = HostwrightIdentity.version) throws -> ClusterWorkerPlanSliceRequest {
            try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: node, operationUUID: operation, binding: binding, command: .up,
                timeoutSeconds: 60, parallelism: 2, assignmentGenerations: [node: 7, control: 2], controlRelease: release
            )
        }
        try await fixture.withSession(workerStore: workerStore, planSlice: { request, handoff in
            XCTAssertEqual(request.targetNodeUUID, fixture.workerID)
            if let offered = request.offer {
                XCTAssertEqual(offered, offer)
                XCTAssertNil(request.binding)
            } else {
                XCTAssertEqual(request.binding, binding)
            }
            XCTAssertEqual(request.operationUUID, operation)
            XCTAssertEqual(request.assignmentGenerations, [fixture.workerID: 7, control: 2])
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: control))
            seen.withLock { $0.append(request.requestUUID) }
            return result
        }, executeSlice: { request, confirmation, handoff, requireLiveSession in
            try requireLiveSession()
            validator.withLock { $0 = requireLiveSession }
            XCTAssertEqual(request.targetNodeUUID, fixture.workerID)
            XCTAssertEqual(request.binding, binding)
            XCTAssertEqual(confirmation, binding.nodePlanSHA256)
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: control))
            confirmed.withLock { $0.append(request.requestUUID) }
            return ClusterWorkerExecuteSliceResult(status: .succeeded, operationUUID: operation, nodePlanSHA256: confirmation)
        }, deliverReadiness: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: control))
            XCTAssertEqual(request.binding, binding)
            delivered.withLock { $0.append(contentsOf: request.facts) }
        }, collectReadiness: { request, handoff in
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: control))
            XCTAssertEqual(request.binding, binding)
            return request.targets == [localTarget] ? [localReady] : [ready]
        }) { session, timeout in
            let foreign = try request(node: UUID())
            do {
                _ = try await session.planSlice(foreign, timeout: timeout)
                XCTFail("The TLS-observed worker did not match the request target.")
            } catch {
                XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
            }
            do {
                _ = try await session.executeSlice(foreign, confirmation: binding.nodePlanSHA256, timeout: timeout)
                XCTFail("The enrolled worker link must refuse execution for another node.")
            } catch {
                XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
            }
            XCTAssertTrue(seen.withLock { $0.isEmpty })
            XCTAssertTrue(confirmed.withLock { $0.isEmpty })
            let capacity = try await session.readCompatibleCapacity(timeout: timeout)
            XCTAssertEqual(capacity.capacity.nodeID, fixture.workerID)
            let wrongRelease = HostwrightIdentity.version == "0.0.1" ? "0.0.2" : "0.0.1"
            let skewed = try request(node: fixture.workerID, release: wrongRelease)
            do {
                _ = try await session.planSlice(skewed, timeout: timeout)
                XCTFail("A version-skewed control session must not reach the assignment planner.")
            } catch {
                XCTAssertTrue(seen.withLock { $0.isEmpty })
            }
            let expected = try request(node: fixture.workerID)
            let hash = try await session.planSlice(expected, timeout: timeout)
            XCTAssertEqual(hash, result)
            let offered = try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: fixture.workerID, operationUUID: operation, offer: offer, command: .up,
                timeoutSeconds: 60, parallelism: 2, assignmentGenerations: [fixture.workerID: 7, control: 2]
            )
            let offerHash = try await session.planSlice(offered, timeout: timeout)
            XCTAssertEqual(offerHash, result)
            XCTAssertEqual(seen.withLock { $0 }, [expected.requestUUID, offered.requestUUID])
            do {
                _ = try await session.executeSlice(expected, confirmation: result, timeout: timeout)
                XCTFail("A confirmation for another digest must not reach runtime execution.")
            } catch {
                XCTAssertTrue(confirmed.withLock { $0.isEmpty })
            }
            let applied = try await session.executeSlice(expected, confirmation: binding.nodePlanSHA256, timeout: timeout)
            XCTAssertEqual(applied.status, .succeeded)
            XCTAssertEqual(applied.operationUUID, operation)
            XCTAssertEqual(confirmed.withLock { $0 }, [expected.requestUUID])
            try await session.deliverReadiness(ClusterWorkerReadinessDelivery(
                targetNodeUUID: fixture.workerID, operationUUID: operation, binding: binding, facts: [ready]
            ), timeout: timeout, authorize: {})
            XCTAssertEqual(delivered.withLock { $0 }, [ready])
            let observation = try await session.collectReadiness(.init(
                targetNodeUUID: fixture.workerID, operationUUID: operation, binding: binding, targets: [localTarget]
            ), timeout: timeout, authorize: {})
            XCTAssertEqual(observation, [localReady])
            let unknown = try ClusterDependencyTarget(
                projectUUID: binding.projectUUID, nodeUUID: fixture.workerID, placementID: UUID(),
                placementEpoch: 1, assignmentGeneration: binding.generation
            )
            do {
                _ = try await session.collectReadiness(.init(
                    targetNodeUUID: fixture.workerID, operationUUID: operation, binding: binding, targets: [unknown]
                ), timeout: timeout, authorize: {})
                XCTFail("The worker reply did not match the requested target.")
            } catch {}
        }
        let afterDisconnect = try XCTUnwrap(validator.withLock { $0 })
        XCTAssertThrowsError(try afterDisconnect())
    }

    func testEnrolledSourceStopTransportRequiresTheNewerFenceAndExactWorker() async throws {
        try await assertEnrolledSupersededStopTransport(scaleDown: false)
    }

    func testEnrolledScaleDownTransportRequiresTheChangedManifestAndExactWorker() async throws {
        try await assertEnrolledSupersededStopTransport(scaleDown: true)
    }

    private func assertEnrolledSupersededStopTransport(scaleDown: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-stop-wire-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: controlStore)
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: "version: 3\nproject: demo\n",
            canonicalPlacementMapJSON: #"{"replicas":[{"epoch":2}]}"#
        )
        let project = UUID()
        let predecessor = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: project, generation: 3, fencingToken: UUID(),
            manifestSHA256: scaleDown ? String(repeating: "a", count: 64) : inputs.manifestSHA256,
            placementMapSHA256: String(repeating: "b", count: 64),
            nodePlanSHA256: String(repeating: "c", count: 64)
        )
        let stop = ClusterWorkerPlanSliceRequest.SupersededStop(predecessor: predecessor, previousOperationUUID: UUID(),
                                                              retiresLocalPlacements: scaleDown)
        let operation = UUID()
        let deadline = 30
        let next = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 5, fencingToken: UUID(), inputs: inputs)
        let oldFence = try ClusterAssignmentOffer(
            assignmentUUID: next.assignmentUUID, projectUUID: project, generation: next.generation, fencingToken: predecessor.fencingToken,
            inputs: inputs
        )
        func request(_ offer: ClusterAssignmentOffer, to node: UUID,
                     scope: ClusterWorkerPlanSliceRequest.SupersededStop? = nil) throws -> ClusterWorkerPlanSliceRequest {
            try .init(targetNodeUUID: node, operationUUID: operation, offer: offer, command: .stop,
                      timeoutSeconds: deadline, parallelism: 1, assignmentGenerations: [node: offer.generation], supersededStop: scope ?? stop)
        }
        XCTAssertThrowsError(try request(oldFence, to: fixture.workerID))
        XCTAssertThrowsError(try request(next, to: fixture.workerID, scope: .init(predecessor: predecessor,
            previousOperationUUID: stop.previousOperationUUID, retiresLocalPlacements: !scaleDown)))
        let expected = try request(next, to: fixture.workerID)
        let hash = String(repeating: "d", count: 64)
        let dispatches = Mutex<[UUID]>([])
        let exactValidator = Mutex<(@Sendable () throws -> Void)?>(nil)
        try await fixture.withSession(workerStore: workerStore, planSlice: { request, handoff in
            XCTAssertEqual(request, expected)
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: fixture.authority.controlNodeUUID))
            dispatches.withLock { $0.append(request.requestUUID) }
            return hash
        }, executeSlice: { request, confirmation, handoff, requireLiveSession in
            try requireLiveSession()
            XCTAssertEqual(request, expected)
            XCTAssertEqual(confirmation, hash)
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: fixture.authority.controlNodeUUID))
            exactValidator.withLock { $0 = requireLiveSession }
            dispatches.withLock { $0.append(request.requestUUID) }
            return .init(status: .succeeded, operationUUID: operation, nodePlanSHA256: confirmation)
        }) { session, timeout in
            let wrong = try request(next, to: UUID())
            do {
                _ = try await session.planSlice(wrong, timeout: timeout)
                XCTFail("The source worker UUID did not match the enrolled link.")
            } catch {
                XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
            }
            XCTAssertTrue(dispatches.withLock { $0.isEmpty })
            let plan = try await session.planSlice(expected, timeout: timeout)
            XCTAssertEqual(plan, hash)
            let receipt = try await session.executeSlice(expected, confirmation: plan, timeout: timeout)
            XCTAssertEqual(receipt.status, .succeeded)
            XCTAssertEqual(dispatches.withLock { $0 }, [expected.requestUUID, expected.requestUUID])
        }
        let validate = try XCTUnwrap(exactValidator.withLock { $0 })
        XCTAssertThrowsError(try validate())
    }

    func testControllerDispatchRequiresTheClusterDigestAndCurrentMembership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-control-dispatch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let controlStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try controlStore.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: controlStore)
        let node = fixture.workerID
        let project = UUID()
        let operation = UUID()
        let manifest = try ManifestValidator.validated("""
            version: 3
            project: demo
            services:
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """)
        let placement = ClusterPlacementMap(projectUUID: project, replicas: [
            ClusterReplicaPlacement(serviceName: "web", replicaIndex: 0, nodeUUID: node, epoch: 1)
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: UUID(), projectUUID: project, generation: 1, fencingToken: UUID(),
            inputs: ClusterAssignmentRecoveryInputs(
                canonicalManifest: ManifestCanonicalEncoder.encode(manifest),
                canonicalPlacementMapJSON: String(decoding: encoder.encode(placement), as: UTF8.self)
            )
        )
        let localDigest = String(repeating: "a", count: 64)
        let applied = Mutex(0)
        try await fixture.withSession(workerStore: workerStore, planSlice: { request, _ in
            XCTAssertEqual(request.offer, offer)
            XCTAssertEqual(request.operationUUID, operation)
            return localDigest
        }, executeSlice: { request, confirmation, _, _ in
            XCTAssertEqual(request.offer, offer)
            XCTAssertEqual(confirmation, localDigest)
            applied.withLock { $0 += 1 }
            return ClusterWorkerExecuteSliceResult(status: .succeeded, operationUUID: operation, nodePlanSHA256: confirmation)
        }) { session, _ in
            let repository = ClusterWorkerRemovalRepository(store: controlStore)
            let links = DaemonClusterControlLinks()
            let registered = DaemonClusterControlLinks.Link(
                target: ClusterWorkerEndpointRepository.Endpoint(
                    nodeUUID: node, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256
                ),
                authority: fixture.authority, session: session
            )
            try links.register(registered, repository: repository)
            let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: repository, links: links)
            let preview = try await dispatch.preview(
                offers: [node: offer], operationUUID: operation, command: .up, timeoutSeconds: 60, parallelism: 1
            )
            XCTAssertEqual(preview.commitment.nodePlans.first?.nodePlanSHA256, localDigest)
            XCTAssertNotEqual(preview.commitment.clusterPlanSHA256, localDigest)
            do {
                _ = try await dispatch.execute(preview, confirmation: localDigest)
                XCTFail("A node digest must not authorize the cluster operation.")
            } catch {
                XCTAssertEqual(error as? ClusterPlanCommitmentError, .confirmationMismatch)
            }
            XCTAssertEqual(applied.withLock { $0 }, 0)
            let outcomes = try await dispatch.execute(preview, confirmation: preview.commitment.clusterPlanSHA256)
            XCTAssertEqual(outcomes.map(\.nodeUUID), [node])
            XCTAssertEqual(outcomes.first?.result?.status, .succeeded)

            var saved: ClusterWorkerExecuteSliceResult?
            XCTAssertTrue(links.recordIfCurrent(registered) { saved = outcomes.first?.result })
            XCTAssertEqual(saved?.status, .succeeded)
            links.discard(registered)
            XCTAssertFalse(links.recordIfCurrent(registered) { XCTFail("A disconnected link must not record its receipt.") })

            _ = try repository.revokeWorker(node, authority: fixture.authority, operationUUID: UUID())
            do {
                _ = try await dispatch.execute(preview, confirmation: preview.commitment.clusterPlanSHA256)
                XCTFail("A changed membership must invalidate the confirmation.")
            } catch {
                XCTAssertEqual(error as? DaemonClusterWorkerLifecycleDispatch.DispatchError, .controlUnavailable)
            }
            XCTAssertEqual(applied.withLock { $0 }, 1)
        }
    }

    func testClusterUpCommandRecoversLostReceiptAcrossReopenedWorkerAndControl() async throws {
        try await verifyClusterUpRecovery(provider: nil)
    }

    func testClusterUpFencesExplicitProviderAcrossLostReceiptAndReopen() async throws {
        try await verifyClusterUpRecovery(provider: .appleCLI)
    }

    private func verifyClusterUpRecovery(provider: RuntimeProviderSelection?) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-up-lost-receipt-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let workerStore = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try store.migrate()
        try workerStore.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: store)
        let authority = fixture.authority
        try workerStore.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_membership (singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                    certificate_generation, membership_epoch) VALUES (1, ?, ?, ?, ?, ?, ?)
                """, bindings: [
                    .text(authority.clusterUUID.uuidString.lowercased()), .text(fixture.workerID.uuidString.lowercased()),
                    .text(authority.controlNodeUUID.uuidString.lowercased()), .text(authority.authoritySHA256),
                    .int64(authority.authorityGeneration), .int64(authority.membershipEpoch)
                ])
        }
        let workerOwner = "receipt-test-owner"
        let identity = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-receipt-fixture",
                                    codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let now = ISO8601DateFormatter().string(from: Date())
        try workerStore.controlIdentities.bootstrap(.init(subjectID: workerOwner, userID: 501, codeIdentity: identity,
                                                          declaredBySubjectID: workerOwner, declaredAt: now, updatedAt: now))
        try workerStore.rbac.bootstrapDefaultRolesAndOwner(subjectID: workerOwner, timestamp: now)

        let workerAuthority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: authority.clusterUUID, nodeUUID: fixture.workerID, controlNodeUUID: authority.controlNodeUUID,
            caSHA256: authority.authoritySHA256, certificateGeneration: authority.authorityGeneration,
            membershipEpoch: authority.membershipEpoch, controlRelease: HostwrightIdentity.version, expiresAt: Date().addingTimeInterval(90)
        )
        let roster = ClusterNodeRepository(store: store)
        let links = DaemonClusterControlLinks()
        let plan = Mutex<LifecyclePlan?>(nil)
        let firstRequest = Mutex<ClusterWorkerPlanSliceRequest?>(nil)
        let controlAudit = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let text = """
            version: 3
            project: demo
            services:
              web:
                image: local/web:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """
        let manifestPath = "demo's project.yaml"
        let providerArguments = provider.map { ["--runtime-provider", $0.rawValue] } ?? []
        let arguments = ["up", manifestPath, "--cluster", "--output", "json", "--timeout", "73", "--parallelism", "2"] + providerArguments
        func register(_ session: ClusterEnrolledHeartbeat.ControlSession) throws {
            try links.register(.init(
                target: ClusterWorkerEndpointRepository.Endpoint(
                    nodeUUID: fixture.workerID, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256
                ), authority: authority, session: session
            ), repository: ClusterWorkerRemovalRepository(store: store))
        }
        func environment(store: SQLiteStateStore) -> CLIEnvironment {
            let controller = DaemonClusterLifecycleCommand(store: store, links: links, auditRecorder: controlAudit)
            var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: "test-controller")
            environment.readBoundedTextFile = { _, _ in text }
            environment.runClusterLifecycle = { options, manifest, subject, _ in
                try await controller.run(options, text: manifest, subject: subject)
            }
            return environment
        }
        enum TestFailure: Error { case receiptDropped, runtimeAccess }

        let confirmation = try await fixture.withSession(workerStore: workerStore, planSlice: { request, _ in
            XCTAssertEqual(request.runtimeProvider, provider)
            let offer = try XCTUnwrap(request.offer)
            let scope = ClusterLifecyclePlanScope(
                nodeUUID: fixture.workerID, assignmentGeneration: offer.generation, placementMapSHA256: offer.inputs.placementMapSHA256,
                fencingToken: offer.fencingToken, operationUUID: request.operationUUID, remoteGates: []
            )
            let planned = try LifecyclePlan(
                command: .up, projectID: "project-demo", projectName: "demo", projectResourceUUID: offer.projectUUID.uuidString.lowercased(),
                projectGeneration: 1, providerID: .appleContainerCLI, providerGeneration: 1, manifestSHA256: offer.inputs.manifestSHA256,
                observationSHA256: String(repeating: "a", count: 64), capabilitySHA256: String(repeating: "b", count: 64),
                nodes: [], clusterScope: scope
            )
            plan.withLock { $0 = planned }
            return planned.planSHA256
        }, executeSlice: { request, digest, _, requireLiveSession in
            XCTAssertEqual(request.runtimeProvider, provider)
            do {
                let planned = try XCTUnwrap(plan.withLock { $0 })
                XCTAssertEqual(digest, planned.planSHA256)
                let offer = try XCTUnwrap(request.offer)
                let binding = try offer.confirmed(nodePlanSHA256: digest)
                let intent = try LifecycleSagaExecutor.acceptedWorkerIntent(planned)
                XCTAssertEqual(try ClusterWorkerAssignmentJournal(store: workerStore).accept(
                    binding, inputs: offer.inputs, operationUUID: request.operationUUID, authority: workerAuthority, intent: intent,
                    requireLiveSession: requireLiveSession
                ), .accepted)
                _ = try workerStore.operationGroups.resumeInterrupted(
                    groupID: intent.id, expectedFencingToken: intent.fencingToken, lockOwner: "receipt-test-worker",
                    lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)), updatedAt: now
                )
                try workerStore.operationGroups.finish(
                    groupID: intent.id, status: .succeeded, checkpoint: "verified",
                    manualRecoveryHintRedacted: "", updatedAt: now, metadataJSONRedacted: "{}"
                )
            } catch {
                XCTFail("Worker fixture did not persist completion before dropping the receipt: \(error)")
                throw error
            }
            firstRequest.withLock { $0 = request }
            throw TestFailure.receiptDropped
        }, pressureProbe: NominalWorkerPressure(), workerExecutionAudit: workerAudit) { session, timeout in
            let report = try await session.readCompatibleCapacity(timeout: timeout)
            try roster.recordWorkerReport(report, authenticatedWorker: .init(
                clusterUUID: authority.clusterUUID, nodeUUID: fixture.workerID,
                certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
            ), authority: authority)
            try register(session)
            let initial = environment(store: store)
            let dryRun = HostwrightCLI.run(arguments: arguments + ["--dry-run"], environment: initial)
            XCTAssertEqual(dryRun.exitCode, 0, dryRun.standardError)
            let planned = try JSONDecoder().decode(ClusterUpResult.self, from: Data(dryRun.standardOutput.utf8))
            if provider != nil {
                let altered = Array(arguments.dropLast(2)) + ["--runtime-provider", "containerization", "--confirm-plan", planned.clusterPlanSHA256]
                let denied = HostwrightCLI.run(arguments: altered, environment: initial)
                XCTAssertNotEqual(denied.exitCode, 0)
                XCTAssertNil(firstRequest.withLock { $0 })
            }
            let result = HostwrightCLI.run(arguments: arguments + ["--confirm-plan", planned.clusterPlanSHA256], environment: initial)
            XCTAssertEqual(result.exitCode, 1)
            let incomplete = try JSONDecoder().decode(ClusterUpResult.self, from: Data(result.standardOutput.utf8))
            XCTAssertEqual(incomplete.nodeOutcomes.map(\.status), ["unconfirmed"])
            XCTAssertNil(planned.retryArguments)
            XCTAssertEqual(incomplete.retryArguments, [
                "up", manifestPath, "--cluster", "--confirm-plan", incomplete.clusterPlanSHA256,
                "--timeout", "73", "--parallelism", "2"
            ] + providerArguments + ["--output", "json"])
            XCTAssertTrue(incomplete.retryCommand.contains("'demo'\\''s project.yaml'"))
            XCTAssertTrue(incomplete.retryCommand.hasSuffix("--output json"))
            return incomplete
        }

        let reopenedStore = SQLiteStateStore(configuration: store.configuration)
        let reopenedWorker = SQLiteStateStore(configuration: workerStore.configuration)
        let original = try XCTUnwrap(firstRequest.withLock { $0 })
        let durable = try XCTUnwrap(reopenedWorker.operationGroups.loadAll().first)
        XCTAssertEqual(durable.status, .succeeded)
        XCTAssertEqual(durable.operationID, confirmation.operationUUID.uuidString.lowercased())
        var workerEnvironment = CLIEnvironment.live
        workerEnvironment.localPathResolution = { _ in
            try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: reopenedWorker.path, homeDirectory: root.path, environment: [:])
        }
        workerEnvironment.runtimeAdapterForProvider = { _ in throw TestFailure.runtimeAccess }
        let execution = DaemonWorkerLifecycleExecution(store: reopenedWorker, environment: workerEnvironment)
        let refusals = Mutex<[ClusterAssignmentStateError]>([])
        try await fixture.withSession(workerStore: reopenedWorker, executeSlice: { request, digest, _, requireLiveSession in
            XCTAssertEqual(request.offer, original.offer)
            XCTAssertEqual(request.operationUUID, original.operationUUID)
            XCTAssertEqual(request.runtimeProvider, provider)
            do {
                return try await execution.execute(
                    request, confirmation: digest, options: .init(command: .up, stateDatabasePath: reopenedWorker.path,
                        confirmationPlanSHA256: digest, dryRun: false, runtimeProvider: request.runtimeProvider ?? .automatic,
                        timeoutSeconds: request.timeoutSeconds, parallelism: request.parallelism),
                    authority: workerAuthority, requireLiveSession: requireLiveSession
                )
            } catch let error as ClusterAssignmentStateError {
                refusals.withLock { $0.append(error) }
                throw error
            }
        }, workerExecutionAudit: workerAudit) { session, timeout in
            try register(session)
            let reopened = environment(store: reopenedStore)
            let command = try XCTUnwrap(confirmation.retryArguments)
            let retried = HostwrightCLI.run(arguments: command, environment: reopened)
            XCTAssertEqual(retried.exitCode, 0, retried.standardError)
            let returned = try JSONDecoder().decode(ClusterUpResult.self, from: Data(retried.standardOutput.utf8))
            XCTAssertEqual(returned.operationUUID, confirmation.operationUUID)
            XCTAssertEqual(returned.nodeOutcomes.map(\.status), ["alreadySucceeded"])
            let project = try XCTUnwrap(original.offer?.projectUUID)
            let entry = try XCTUnwrap(ClusterInitialUpJournal(store: reopenedStore).load(project: project))
            XCTAssertEqual(entry.operationUUID, confirmation.operationUUID)
            XCTAssertEqual(entry.options.runtimeProvider, provider)
            XCTAssertEqual(entry.outcomes[fixture.workerID]?.status, .executed)
            let offer = try XCTUnwrap(original.offer)
            let successor = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project,
                generation: offer.generation + 1, fencingToken: UUID(), inputs: offer.inputs)
            let successorBinding = try successor.confirmed(nodePlanSHA256: String(repeating: "d", count: 64))
            let journal = ClusterWorkerAssignmentJournal(store: reopenedWorker)
            XCTAssertEqual(try journal.accept(successorBinding, inputs: successor.inputs,
                operationUUID: UUID(), authority: workerAuthority), .accepted)
            let events = try reopenedWorker.events.loadAll()
            do {
                _ = try await session.executeSlice(original, confirmation: durable.planHash, timeout: timeout)
                XCTFail("The original execution must be refused after acceptance of a newer generation.")
            } catch {
                XCTAssertEqual(refusals.withLock { $0 }, [.staleAssignment])
            }
            XCTAssertEqual(try journal.current(project: project)?.binding, successorBinding)
            XCTAssertEqual(try reopenedWorker.events.loadAll(), events)

            links.discardAbsent([])
            let replay = HostwrightCLI.run(arguments: command, environment: reopened)
            XCTAssertEqual(replay.exitCode, 0, replay.standardError)
            XCTAssertTrue(replay.standardOutput.contains("alreadySucceeded"))
        }
        XCTAssertEqual(try reopenedWorker.operationGroups.loadAll(), [durable])
        XCTAssertTrue(try reopenedWorker.operationGroupSteps.loadAll().isEmpty)
        func signedExecutions(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
            let export = try trail.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(export).health, .healthy)
            return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
                .filter { $0.reasonCode.hasPrefix("cluster.assignment.up.") }
        }
        let controlRecords = try signedExecutions(controlAudit)
        let attemptIDs = Set(controlRecords.compactMap(\.requestID))
        let workerRecords = try signedExecutions(workerAudit).filter { $0.requestID.map(attemptIDs.contains) ?? false }
        XCTAssertEqual(attemptIDs.count, 2)
        XCTAssertEqual(controlRecords.map(\.outcome), ["issued", "unconfirmed", "issued", "alreadySucceeded"])
        XCTAssertEqual(workerRecords.map(\.outcome), ["accepted", "unconfirmed", "accepted", "alreadySucceeded"])
        XCTAssertEqual(controlRecords.map(\.requestID), workerRecords.map(\.requestID))
        XCTAssertEqual(controlRecords.map(\.operationRef), workerRecords.map(\.operationRef))
        XCTAssertEqual(controlRecords.map(\.payloadDigest), workerRecords.map(\.payloadDigest))
    }

    func testClusterUpSpansTwoWorkersAndResumesWithCompletedWorkerOffline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-up-two-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let firstStore = SQLiteStateStore(path: root.appendingPathComponent("first.sqlite").path)
        let secondStore = SQLiteStateStore(path: root.appendingPathComponent("second.sqlite").path)
        try store.migrate()
        try firstStore.migrate()
        try secondStore.migrate()
        let workers = try MeasuredWorkerLink.makeWorkers(controlStore: store, count: 2)
        let first = workers[0]
        let second = workers[1]
        let links = DaemonClusterControlLinks()
        let roster = ClusterNodeRepository(store: store)
        let repository = ClusterWorkerRemovalRepository(store: store)
        let subjectID = "cluster-recovery-owner"
        let signingIdentity = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-recovery-fixture",
                                           codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(ControlPeerIdentityRecord(
            subjectID: subjectID, userID: 501, codeIdentity: signingIdentity, declaredBySubjectID: subjectID,
            declaredAt: timestamp, updatedAt: timestamp
        ))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subjectID, timestamp: timestamp)
        let actor = LocalSubject(identifier: subjectID, userID: 501, codeIdentityHash: signingIdentity.codeDirectoryHash)
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-two-workers")))
        @Sendable func lifecycle(_ state: SQLiteStateStore) -> DaemonClusterLifecycleCommand {
            DaemonClusterLifecycleCommand(store: state, links: links, authorization: .init(
                store: state, rbac: RBACAuthorizationEngine(repository: state.rbac), admission: AdmissionPolicyEngine(repository: state.admission)
            ))
        }
        let firstDigest = String(repeating: "a", count: 64)
        let secondDigest = String(repeating: "b", count: 64)
        let firstRequests = Mutex<[ClusterWorkerPlanSliceRequest]>([])
        let secondRequests = Mutex<[ClusterWorkerPlanSliceRequest]>([])
        let manifest = """
            version: 3
            project: two-workers
            services:
              web:
                image: local/web:latest
                replicas: 2
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """

        func recordReport(
            _ worker: MeasuredWorkerLink, session: ClusterEnrolledHeartbeat.ControlSession, timeout: Duration,
            advanceCapacity: Bool = false
        ) async throws {
            let measured = try await session.readCompatibleCapacity(timeout: timeout)
            let previous = try roster.load(nameOrUUID: worker.workerID.uuidString)?.capacity?.capacity
            let capacity = if let previous, !advanceCapacity { previous }
            else {
                try SchedulerNodeCapacitySnapshot(
                    nodeID: worker.workerID, capacity: ResourceVector(["cpu": 1, "memory": 1_073_741_824]),
                    generation: previous.map { $0.generation + 1 } ?? measured.capacity.generation,
                    observedAt: measured.capacity.observedAt
                )
            }
            let report = try ClusterNodeCapacityReport(
                capacity: capacity, pressure: measured.pressure, productVersion: measured.productVersion
            )
            try roster.recordWorkerReport(report, authenticatedWorker: .init(
                clusterUUID: worker.authority.clusterUUID, nodeUUID: worker.workerID,
                certificateGeneration: worker.authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
            ), authority: worker.authority)
        }

        func register(_ worker: MeasuredWorkerLink, session: ClusterEnrolledHeartbeat.ControlSession, timeout: Duration) async throws {
            try await recordReport(worker, session: session, timeout: timeout)
            try links.register(.init(
                target: ClusterWorkerEndpointRepository.Endpoint(
                    nodeUUID: worker.workerID, address: "127.0.0.1:4431", serverSHA256: session.worker.certificateSHA256
                ), authority: worker.authority, session: session
            ), repository: repository)
        }

        @Sendable func options(_ digest: String? = nil) -> LifecycleCLIOptions {
            LifecycleCLIOptions(
                command: .up, manifestPath: "two-workers.yaml", confirmationPlanSHA256: digest,
                dryRun: digest == nil, cluster: true, output: .json
            )
        }

        try await first.withSession(workerStore: firstStore, planSlice: { request, _ in
            XCTAssertEqual(request.assignmentGenerations, [first.workerID: 1, second.workerID: 1])
            return firstDigest
        }, executeSlice: { request, confirmation, _, _ in
            firstRequests.withLock { $0.append(request) }
            XCTAssertEqual(confirmation, firstDigest)
            if request.offer?.projectUUID == project {
                let snapshot = try await lifecycle(store).run(options(), text: manifest, subject: subjectID)
                let result = try JSONDecoder().decode(ClusterUpResult.self, from: Data(snapshot.standardOutput.utf8))
                XCTAssertEqual(result.nodes?.first { $0.nodeUUID == first.workerID }?.outcome, .init(status: .pending))
                XCTAssertEqual(result.nodeOutcomes.first { $0.nodeUUID == first.workerID }?.status, "pending")
            }
            return .init(status: .succeeded, operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
        }, pressureProbe: NominalWorkerPressure()) { firstSession, firstTimeout in
            try await register(first, session: firstSession, timeout: firstTimeout)
            try await second.withSession(workerStore: secondStore, planSlice: { request, _ in
                XCTAssertEqual(request.assignmentGenerations, [first.workerID: 1, second.workerID: 1])
                return secondDigest
            }, executeSlice: { request, confirmation, _, _ in
                let count = secondRequests.withLock { requests in
                    requests.append(request)
                    return requests.count(where: { $0.operationUUID == request.operationUUID })
                }
                XCTAssertEqual(confirmation, secondDigest)
                let hold: ClusterWorkerExecuteSliceResult.Status = request.offer?.projectUUID == project ? .interrupted : .safeHold
                return .init(status: count == 1 ? hold : .succeeded,
                             operationUUID: request.operationUUID, nodePlanSHA256: confirmation)
            }, pressureProbe: NominalWorkerPressure()) { secondSession, secondTimeout in
                try await register(second, session: secondSession, timeout: secondTimeout)
                let initial = lifecycle(store)
                func caller(project: UUID, digest: String) throws -> ClusterLifecycleCaller {
                    let route = try CLIControlRoute.classify(arguments: [
                        "up", "two-workers.yaml", "--cluster", "--confirm-plan", digest, "--output", "json"
                    ]).withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
                    return ClusterLifecycleCaller(
                        request: .init(protocolRevision: .current, requestID: project.uuidString.lowercased(),
                                       operation: route.operation, timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor
                    )
                }
                func previewUp() async throws -> ClusterUpResult {
                    let output = try await initial.run(options(), text: manifest, subject: subjectID)
                    return try JSONDecoder().decode(ClusterUpResult.self, from: Data(output.standardOutput.utf8))
                }
                func requireStalePlacementRefusal(_ preview: ClusterUpResult) async throws {
                    let digest = preview.clusterPlanSHA256
                    do {
                        _ = try await initial.run(options(digest), text: manifest, subject: subjectID,
                                                  caller: caller(project: project, digest: digest))
                        XCTFail("Changed placement evidence must refuse the confirmation before dispatch.")
                    } catch let error as HostwrightDiagnostic {
                        XCTAssertEqual(error.code, .daemonConflict)
                        XCTAssertTrue(error.message.contains("placement changed"))
                    }
                    XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
                    XCTAssertTrue(firstRequests.withLock { $0.isEmpty })
                    XCTAssertTrue(secondRequests.withLock { $0.isEmpty })
                }

                let beforeLabel = try await previewUp()
                try roster.metadata.apply(.label(key: "zone", value: "west"), to: first.workerID)
                try await requireStalePlacementRefusal(beforeLabel)
                let beforeCapacity = try await previewUp()
                try await recordReport(second, session: secondSession, timeout: secondTimeout, advanceCapacity: true)
                try await requireStalePlacementRefusal(beforeCapacity)
                let preview = try await previewUp()
                XCTAssertNotEqual(preview.operationUUID, beforeCapacity.operationUUID)
                XCTAssertEqual(Set(preview.nodeOutcomes.map(\.nodeUUID)), [first.workerID, second.workerID])
                XCTAssertEqual(preview.status, "planned")
                XCTAssertEqual(preview.placement?.projectUUID, project)
                XCTAssertEqual(preview.nodePlans?.map(\.nodeUUID), preview.nodeOutcomes.map(\.nodeUUID))
                try await recordReport(second, session: secondSession, timeout: secondTimeout)
                let unchanged = try await previewUp()
                XCTAssertEqual(unchanged.operationUUID, preview.operationUUID)
                XCTAssertEqual(unchanged.clusterPlanSHA256, preview.clusterPlanSHA256)
                XCTAssertEqual(unchanged.nodePlans, preview.nodePlans)
                let confirmation = options(preview.clusterPlanSHA256)
                let originalCaller = try caller(project: project, digest: preview.clusterPlanSHA256)
                let applied = try await initial.run(confirmation, text: manifest, subject: subjectID, caller: originalCaller)
                let partial = try JSONDecoder().decode(ClusterUpResult.self, from: Data(applied.standardOutput.utf8))
                XCTAssertEqual(applied.exitCode, 1)
                XCTAssertEqual(partial.status, "incomplete")
                XCTAssertEqual(Set(partial.nodeOutcomes.map(\.status)), ["succeeded", "interrupted"])
                func completions(_ state: SQLiteStateStore) throws -> [ClusterEventPayload] {
                    try state.events.loadAll().filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                        .compactMap(ClusterEventPayload.decode).filter { $0.clusterOperationUUID == preview.operationUUID }
                }
                XCTAssertEqual(try completions(store).map(\.nodeUUID), [first.workerID])
                let receiptsBeforeRetry = firstRequests.withLock { $0.count } + secondRequests.withLock { $0.count }
                let savedPreview = try await initial.run(options(), text: manifest, subject: subjectID)
                let stored = try JSONDecoder().decode(ClusterUpResult.self, from: Data(savedPreview.standardOutput.utf8))
                XCTAssertEqual(savedPreview.exitCode, 1)
                XCTAssertEqual(stored.projectUUID, project)
                XCTAssertEqual(stored.operationUUID, partial.operationUUID)
                XCTAssertEqual(stored.clusterPlanSHA256, partial.clusterPlanSHA256)
                XCTAssertEqual(Set(stored.nodes?.map(\.outcome.status) ?? []), [.executed, .held])
                XCTAssertEqual(Set(stored.nodeOutcomes.map(\.status)), ["succeeded", "interrupted"])
                XCTAssertEqual(firstRequests.withLock { $0.count } + secondRequests.withLock { $0.count }, receiptsBeforeRetry)

                let secondProject = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(
                    kind: "project", identifier: "project-another-project"
                )))
                let secondManifest = manifest.replacingOccurrences(of: "project: two-workers", with: "project: another-project")
                let secondDryRun = try await initial.run(options(), text: secondManifest, subject: subjectID)
                let secondPreview = try JSONDecoder().decode(ClusterUpResult.self, from: Data(secondDryRun.standardOutput.utf8))
                let secondApplied = try await initial.run(
                    options(secondPreview.clusterPlanSHA256), text: secondManifest, subject: subjectID,
                    caller: caller(project: secondProject, digest: secondPreview.clusterPlanSHA256)
                )
                XCTAssertEqual(secondApplied.exitCode, 1)
                let held = try JSONDecoder().decode(ClusterUpResult.self, from: Data(secondApplied.standardOutput.utf8))
                XCTAssertEqual(held.nodes?.first { $0.nodeUUID == second.workerID }?.outcome.status, .held)
                XCTAssertEqual(held.nodes?.first { $0.nodeUUID == second.workerID }?.outcome.result, "safeHold")
                XCTAssertTrue(held.retryArguments?.contains(held.clusterPlanSHA256) == true)

                try roster.metadata.apply(.label(key: "zone", value: "east"), to: first.workerID)
                links.discardAbsent([second.workerID])
                let reopened = SQLiteStateStore(configuration: store.configuration)
                let journal = ClusterInitialUpJournal(store: reopened)
                let saved = try XCTUnwrap(journal.load(project: project))
                XCTAssertEqual(saved.operationUUID, preview.operationUUID)
                XCTAssertEqual(saved.outcomes[first.workerID]?.status, .executed)
                XCTAssertEqual(saved.outcomes[second.workerID]?.status, .held)
                XCTAssertEqual(try reopened.operationGroups.loadAll().count, 0)
                let corruptProjects = try (1...8).map { index in
                    try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", index)))
                }
                let sourceOperation = saved.operationUUID.uuidString.lowercased()
                try reopened.withValidatedConnection { connection in
                    try connection.transaction {
                        for project in corruptProjects {
                            let corruptProjectKey = SQLiteValue.text(project.uuidString.lowercased())
                            let corruptOperationKey = SQLiteValue.text(UUID().uuidString.lowercased())
                            try connection.run("""
                                INSERT INTO cluster_operation_groups (cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction,
                                    lifecycle_command, canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json)
                                SELECT ?, ?, cluster_plan_sha256, direction, lifecycle_command, 'invalid retained manifest', placement_map_json,
                                    execution_options_json, node_outcomes_json
                                FROM cluster_operation_groups WHERE cluster_operation_uuid = ?
                                """, bindings: [corruptOperationKey, corruptProjectKey, .text(sourceOperation)])
                            try connection.run("""
                                INSERT INTO cluster_assignments (assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation,
                                    fencing_token, slice_sha256, manifest_sha256, node_plan_sha256, state)
                                SELECT ?, ?, ?, node_uuid, generation, ?, slice_sha256, manifest_sha256, node_plan_sha256, state
                                FROM cluster_assignments WHERE cluster_operation_uuid = ? AND node_uuid = ?
                                """, bindings: [.text(UUID().uuidString.lowercased()), corruptOperationKey, corruptProjectKey,
                                    .text(UUID().uuidString.lowercased()), .text(sourceOperation), .text(second.workerID.uuidString.lowercased())])
                        }
                    }
                }
                let invalidPage = try journal.recoveryProjects(after: nil, authority: first.authority)
                XCTAssertEqual(invalidPage.projects, corruptProjects)
                XCTAssertTrue(invalidPage.hasMore)
                for project in corruptProjects {
                    XCTAssertThrowsError(try journal.load(project: project))
                }
                let lastInvalid = try XCTUnwrap(corruptProjects.last)
                let restarted = lifecycle(reopened)
                try reopened.withValidatedConnection {
                    try $0.run("UPDATE peer_identities SET generation = 2 WHERE subject_id = ?", bindings: [.text(subjectID)])
                }
                let staleContinuation = try await restarted.recover(after: nil)
                XCTAssertEqual(staleContinuation, lastInvalid)
                let staleFinalPage = try await restarted.recover(after: lastInvalid)
                XCTAssertNil(staleFinalPage)
                XCTAssertEqual(secondRequests.withLock { $0.count }, 2)
                XCTAssertEqual(try journal.load(project: project), saved)
                try reopened.withValidatedConnection {
                    try $0.run("UPDATE peer_identities SET generation = 1 WHERE subject_id = ?", bindings: [.text(subjectID)])
                }
                var cursors: [UUID?] = []
                var delays: [Int] = []
                await DaemonClusterRecoveryLoop.run(wait: { delay in
                    delays.append(delay)
                    switch delays.count {
                    case 1: return .systemWake
                    case 2: return .scheduled
                    default: return .shutdownRequested
                    }
                }, reconcile: { cursor in
                    cursors.append(cursor)
                    return try await restarted.recover(after: cursor)
                })
                XCTAssertEqual(cursors, [nil, nil, lastInvalid])
                XCTAssertEqual(delays, [1, 1, 5])
                XCTAssertEqual(try journal.load(project: project)?.outcomes[second.workerID]?.status, .executed)
                let other = try XCTUnwrap(journal.load(project: secondProject))
                XCTAssertEqual(other.operationUUID, secondPreview.operationUUID)
                XCTAssertEqual(other.outcomes[second.workerID]?.status, .executed)
                _ = try await restarted.recover(after: nil)
                let recovered = try await restarted.run(confirmation, text: manifest, subject: subjectID, caller: originalCaller)
                let complete = try JSONDecoder().decode(ClusterUpResult.self, from: Data(recovered.standardOutput.utf8))
                XCTAssertEqual(recovered.exitCode, 0)
                XCTAssertEqual(complete.operationUUID, preview.operationUUID)
                XCTAssertEqual(Set(complete.nodeOutcomes.map(\.status)), ["alreadySucceeded"])
                XCTAssertEqual(complete.nodes?.map(\.outcome.status), [.executed, .executed])
                let completedEvents = try completions(reopened)
                XCTAssertEqual(completedEvents.count, 2)
                XCTAssertEqual(Set(completedEvents.map(\.nodeUUID)), [first.workerID, second.workerID])
                XCTAssertTrue(completedEvents.allSatisfy { $0.assignmentLatencyMilliseconds != nil })
                XCTAssertEqual(firstRequests.withLock { $0.count }, 2)
                XCTAssertEqual(secondRequests.withLock { $0.count }, 4)
                let attempts = secondRequests.withLock { $0.filter { $0.operationUUID == preview.operationUUID } }
                XCTAssertEqual(attempts.count, 2)
                XCTAssertEqual(attempts.map(\.operationUUID), [preview.operationUUID, preview.operationUUID])
                XCTAssertEqual(attempts.first?.offer, attempts.last?.offer)
                let firstOffer = try XCTUnwrap(firstRequests.withLock { $0.first?.offer })
                let secondOffer = try XCTUnwrap(attempts.first?.offer)
                XCTAssertEqual(firstOffer.inputs, secondOffer.inputs)
                XCTAssertNotEqual(firstOffer.assignmentUUID, secondOffer.assignmentUUID)
            }
        }
    }

    private struct ClusterUpResult: Decodable {
        struct Receipt: Decodable {
            let nodeUUID: UUID
            let outcome: ClusterInitialUpJournal.Outcome
        }
        struct Worker: Decodable {
            let nodeUUID: UUID
            let status: String
        }
        let clusterPlanSHA256: String
        let operationUUID: UUID
        let status: String
        let nodeOutcomes: [Worker]
        let retryCommand: String
        let retryArguments: [String]?
        let placement: ClusterPlacementMap?
        let nodePlans: [ClusterNodePlanReference]?
        let projectUUID: UUID?
        let nodes: [Receipt]?
    }

    private struct Show: Decodable, Sendable { let node: Node }
    private struct List: Decodable, Sendable { let nodes: [Node] }

    private struct Node: Decodable, Equatable, Sendable {
        let nodeUUID: UUID
        let name: String
        let productVersion: String?
        let requiresReauthorization: Bool
        let revokedAtMilliseconds: Int64?
        let capacityStatus: String
        let capacityReceivedAtMilliseconds: Int64?
        let capacity: ClusterNodeCapacityReport?
    }
}

struct MeasuredWorkerLink: Sendable {
    let workerID: UUID
    let authority: ClusterWorkerRemovalAuthority
    private let control: ClusterNodeAgentTransportSecurityAdapter
    private let worker: ClusterNodeAgentTransportSecurityAdapter
    private let controlLeaf: ClusterCertificateIdentityHandle
    private let trust: ClusterCertificateTrustBundle
    private let workerClientSHA256: String

    init(controlStore: SQLiteStateStore) throws {
        self = try Self.makeWorkers(controlStore: controlStore, count: 1)[0]
    }

    private init(
        workerID: UUID, authority: ClusterWorkerRemovalAuthority,
        control: ClusterNodeAgentTransportSecurityAdapter, worker: ClusterNodeAgentTransportSecurityAdapter,
        controlLeaf: ClusterCertificateIdentityHandle, trust: ClusterCertificateTrustBundle, workerClientSHA256: String
    ) {
        self.workerID = workerID
        self.authority = authority
        self.control = control
        self.worker = worker
        self.controlLeaf = controlLeaf
        self.trust = trust
        self.workerClientSHA256 = workerClientSHA256
    }

    static func makeWorkers(controlStore: SQLiteStateStore, count: Int) throws -> [Self] {
        let now = Date()
        let generation = try ClusterCertificateGeneration(1)
        var createdCA: RotationLoopbackCA?
        let identity = try ClusterControlIdentityRepository(store: controlStore).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, node in
            let ca = try RotationLoopbackCA(cluster: .init(uuid: cluster), generation: generation, now: now) {
                ClusterCertificateIdentityHandle(identity: $0, certificateChain: $1, credential: $2)
            }
            createdCA = ca
            return try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: ca.authority.certificateDER)
        }
        let authority = try XCTUnwrap(ClusterWorkerRemovalRepository(store: controlStore).controlAuthority())
        let ca = try XCTUnwrap(createdCA)
        let clusterID = ClusterID(uuid: identity.clusterUUID)
        let controlID = ClusterNodeID(uuid: identity.controlNodeUUID)
        let controlLeaf = try ca.leaf(node: controlID, role: .nodeAgentClient, lifetime: 600, now: now)
        let trust = try ClusterCertificateTrustBundle(clusterID: clusterID, activeGeneration: generation, authorities: [ca.authority])
        let timestamp = try ClusterEnrolledLinkHandshake.milliseconds()
        return try (0..<count).map { index in
            let workerID = UUID()
            let workerNodeID = ClusterNodeID(uuid: workerID)
            let workerLeaf = try ca.leaf(node: workerNodeID, role: .nodeAgentServer, lifetime: 600, now: now)
            let workerClientLeaf = try ca.leaf(node: workerNodeID, role: .nodeAgentClient, lifetime: 600, now: now)
            let control = try ClusterNodeAgentTransportSecurityAdapter(
                side: .client, clusterID: clusterID, localNodeID: controlID, peerNodeID: workerNodeID,
                peerGeneration: generation, localIdentity: controlLeaf.handle, trustBundle: trust, nowMilliseconds: timestamp
            )
            let worker = try ClusterNodeAgentTransportSecurityAdapter(
                side: .server, clusterID: clusterID, localNodeID: workerNodeID, peerNodeID: controlID,
                peerGeneration: generation, localIdentity: workerLeaf.handle, trustBundle: trust, nowMilliseconds: timestamp
            )
            try controlStore.withValidatedConnection { connection in
                try connection.run("""
                    INSERT INTO cluster_nodes (node_uuid, name, role, condition, versions_json, address, certificate_generation,
                        leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                    VALUES (?, ?, 'worker', 'Unknown', '{}', '127.0.0.1:4431', 1, ?, ?, ?)
                    """, bindings: [
                        .text(workerID.uuidString.lowercased()), .text("measured-worker-\(index)"),
                        .int64(Int64(workerLeaf.expiry.timeIntervalSince1970 * 1_000)),
                        .text(workerLeaf.handle.credential.certificateSHA256), .text(workerClientLeaf.handle.credential.certificateSHA256)
                    ])
            }
            return Self(workerID: workerID, authority: authority, control: control, worker: worker,
                        controlLeaf: controlLeaf.handle, trust: trust, workerClientSHA256: workerClientLeaf.handle.credential.certificateSHA256)
        }
    }

    func collectRestoreInventory(
        controlStore: SQLiteStateStore, workerStore: SQLiteStateStore, offline: Self, revokeOnAudit: Bool
    ) async throws {
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: worker)
        defer { listener.cancel() }
        let address = "127.0.0.1:\(port)"
        let projectName = "restore-probe"
        let grantProject = UUID()
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try controlStore.desiredStates.registerProjectForAdmission(StateProjectRecord(
            id: "project-\(projectName)", name: projectName, manifestPath: nil, manifestHash: String(repeating: "a", count: 64),
            createdAt: timestamp, updatedAt: timestamp, resourceUUID: grantProject.uuidString.lowercased(),
            manifestVersion: HostwrightContractVersions.manifest,
            mutationProvider: RuntimeProviderID.appleContainerCLI.rawValue, providerGeneration: 1
        ))
        try controlStore.withValidatedConnection {
            try $0.run("UPDATE cluster_nodes SET address = ? WHERE node_uuid = ?",
                       bindings: [.text(address), .text(workerID.uuidString.lowercased())])
        }
        let initialPolicy = ClusterSecretPolicyRepository(store: controlStore)
        let scope = try initialPolicy.resolve(node: workerID.uuidString, project: projectName)
        try initialPolicy.set(allowed: true, scope: scope)
        XCTAssertTrue(try initialPolicy.allowsWorker(workerID, projectUUID: grantProject))
        let maintenance = try StateMaintenanceService(store: controlStore)
        let backup = try maintenance.createBackup()
        try initialPolicy.set(allowed: false, scope: scope)
        XCTAssertFalse(try initialPolicy.allowsWorker(workerID, projectUUID: grantProject))
        let roster = ClusterWorkerRemovalRepository(store: controlStore)
        _ = try roster.revokeWorker(offline.workerID, authority: authority, operationUUID: UUID())

        let now = Date()
        let stamp = try ClusterEnrollmentToken.milliseconds(now)
        let invitation = ClusterEnrollmentInvitation(
            tokenID: UUID(), clusterUUID: authority.clusterUUID, controlNodeUUID: authority.controlNodeUUID,
            workerNodeUUID: workerID, nodeName: "measured-worker", nodeAddress: address,
            authoritySHA256: authority.authoritySHA256, authorityGeneration: authority.authorityGeneration,
            issuedAtMilliseconds: stamp, expiresAtMilliseconds: stamp + ClusterEnrollmentInvitation.lifetimeMilliseconds
        )
        let membership = ClusterWorkerMembershipRepository(store: workerStore)
        try membership.prepare(invitation) { XCTAssertTrue($0) }
        try membership.install(
            invitation, membershipEpoch: authority.membershipEpoch + 1, serverSHA256: worker.localIdentity.certificateSHA256,
            clientSHA256: workerClientSHA256, expiresAtMilliseconds: stamp + 60_000,
            authorityDER: XCTUnwrap(trust.authorities.first).certificateDER, activateCredentials: {}
        )
        let credential = try membership.workerCredential()
        let assignmentAuthority = try ClusterWorkerAssignmentAuthority(
            clusterUUID: credential.clusterUUID, nodeUUID: credential.nodeUUID, controlNodeUUID: credential.controlNodeUUID,
            caSHA256: credential.authoritySHA256, certificateGeneration: credential.generation,
            membershipEpoch: credential.membershipEpoch, controlRelease: HostwrightIdentity.version,
            expiresAt: now.addingTimeInterval(60)
        )
        let project = UUID()
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: "version: 3\nproject: demo\n",
                                                        canonicalPlacementMapJSON: "{\"projectUUID\":\"\(project.uuidString)\",\"replicas\":[]}")
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(),
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
            nodePlanSHA256: String(repeating: "a", count: 64)
        )
        _ = try ClusterWorkerAssignmentJournal(store: workerStore).accept(
            binding, inputs: inputs, operationUUID: UUID(), authority: assignmentAuthority
        )
        let plan = try maintenance.restorePlan(backupID: backup.backupID)
        _ = try maintenance.restore(backupID: backup.backupID, confirmationToken: plan.confirmationToken)
        let restored = SQLiteStateStore(configuration: controlStore.configuration)
        let repository = ClusterRestoreInventoryRepository(store: restored)
        let request = try XCTUnwrap(repository.pendingRequests().first { $0.workerNodeUUID == workerID })
        let controlAudit = TamperEvidentAuditTrail(store: restored, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: workerStore, keyStore: InMemoryAuditSigningKeyStore())
        let current = Mutex(true)
        let audit = ClusterReadAuditHook(trail: workerAudit) { event in
            if revokeOnAudit, event.reasonCode == "cluster.link.restore-inventory.observed" {
                current.withLock { $0 = false }
            }
        }
        let workerInventory = DaemonClusterRestoreInventory(store: workerStore, auditRecorder: audit)
        let wireRequest = Mutex<Data?>(nil)
        let replyError = Mutex<ClusterNodeAgentTransportSecurityError?>(nil)
        let workerTask = Task {
            try await withQUICTimeout(.seconds(8)) {
                var arrivals = listener.links.makeAsyncIterator()
                let next = await arrivals.next()
                let link = try XCTUnwrap(next)
                defer { link.cancel() }
                guard case .client(let peer) = link.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                try await ClusterEnrolledHeartbeat.serve(
                    on: link, timeout: .seconds(5), authorityForEpoch: { _ in
                        XCTFail("Restore inventory must use its dedicated authentication route.")
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }, sample: {
                        XCTFail("Restore inventory must not sample capacity.")
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }, restoreInventoryAuthority: { epoch in
                        XCTAssertEqual(epoch.value, UInt64(authority.membershipEpoch))
                        return try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID, membershipEpoch: epoch,
                            credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: LiveControlLeaf(peer: peer.peer, isCurrent: { current.withLock { $0 } })
                        )
                    }, restoreInventory: { bytes, session in
                        wireRequest.withLock { $0 = bytes }
                        do {
                            return try await workerInventory.reply(to: bytes, on: session, credential: credential)
                        } catch {
                            replyError.withLock { $0 = error as? ClusterNodeAgentTransportSecurityError }
                            throw error
                        }
                    }
                )
            }
        }
        defer { workerTask.cancel() }
        _ = try await DaemonClusterRestoreInventory(store: restored, auditRecorder: controlAudit).sweep(after: nil) { target in
            guard target.request.workerNodeUUID == workerID else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            return (controlLeaf, trust)
        }
        _ = try await workerTask.value
        if revokeOnAudit {
            XCTAssertEqual(replyError.withLock { $0 }, .handoffAuthorizationFailed(.sessionFenced))
            XCTAssertFalse(current.withLock { $0 })
            XCTAssertTrue(try repository.pendingRequests().contains { $0.workerNodeUUID == workerID })
            return
        }
        try assertRestoreInventoryTraces(request, payload: XCTUnwrap(wireRequest.withLock { $0 }),
            control: (restored, controlAudit), worker: (workerStore, workerAudit))
        XCTAssertEqual(try repository.pendingRequests().map(\.workerNodeUUID), [offline.workerID])
        XCTAssertNil(try ClusterWorkerRemovalRepository(store: restored).controlAuthority())
        try restored.withValidatedConnection(readOnly: true) { connection in
            XCTAssertEqual(try connection.query("""
                SELECT node_uuid, recovery_uuid, node_membership_epoch, next_project_uuid
                FROM cluster_recovery_worker_receipts
                """), [[workerID.uuidString.lowercased(), request.recoveryUUID.uuidString.lowercased(),
                         String(credential.membershipEpoch), nil]])
            XCTAssertEqual(try connection.query("SELECT project_uuid, generation, fencing_token FROM cluster_recovery_generation_floors"),
                           [[project.uuidString.lowercased(), "2", binding.fencingToken.uuidString.lowercased()]])
            XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_secret_policy"), [["0"]])
        }
        let release = ClusterRestoreReleaseRepository(store: restored)
        let proof = try release.authority(recovery: request.recoveryUUID)
        let pin = worker.localIdentity.certificateSHA256
        XCTAssertThrowsError(try release.reauthorize(node: workerID, expectedServerSHA256: pin, proof: proof)) {
            XCTAssertEqual($0 as? ClusterRestoreReleaseError, .recoveryUnavailable)
        }
        XCTAssertThrowsError(try release.release(proof: proof, acknowledgeOffline: [])) {
            XCTAssertEqual($0 as? ClusterRestoreReleaseError, .incompleteInventory)
        }
        let releasedEpoch = try release.release(proof: proof, acknowledgeOffline: [offline.workerID])
        let offlinePin = offline.worker.localIdentity.certificateSHA256
        XCTAssertThrowsError(try release.reauthorize(node: offline.workerID, expectedServerSHA256: offlinePin, proof: proof)) {
            XCTAssertEqual($0 as? ClusterRestoreReleaseError, .unavailableWorker)
        }
        let reauthorizedEpoch = try release.reauthorize(node: workerID, expectedServerSHA256: pin, proof: proof)
        XCTAssertEqual(reauthorizedEpoch, releasedEpoch + 1)
        try restored.withValidatedConnection(readOnly: true) { connection in
            XCTAssertEqual(try connection.query("""
                SELECT requires_reauthorization FROM cluster_nodes WHERE node_uuid = ?
                """, bindings: [.text(workerID.uuidString.lowercased())]), [["0"]])
            XCTAssertEqual(try connection.query("SELECT COUNT(*) FROM cluster_secret_policy"), [["0"]])
        }
        let restoredRoster = ClusterWorkerRemovalRepository(store: restored)
        let resumedAuthority = try XCTUnwrap(restoredRoster.controlAuthority())
        try restoredRoster.requireActiveWorker(workerID, authority: resumedAuthority, presentedLeaf: .server(pin))
        XCTAssertThrowsError(try restoredRoster.requireActiveWorker(
            offline.workerID, authority: resumedAuthority, presentedLeaf: .server(offlinePin)
        )) {
            XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
        }
        let policy = ClusterSecretPolicyRepository(store: restored)
        XCTAssertFalse(try policy.allowsWorker(workerID, projectUUID: grantProject))
        XCTAssertEqual(try policy.resolve(node: workerID.uuidString, project: projectName), scope)
        try policy.set(allowed: true, scope: scope)
        XCTAssertTrue(try policy.allowsWorker(workerID, projectUUID: grantProject))
        XCTAssertFalse(try policy.allowsWorker(offline.workerID, projectUUID: grantProject))
    }

    func ingestMeasurement(
        from workerStore: SQLiteStateStore, into roster: ClusterNodeRepository, pressureProbe: (any HostPressureProbe)? = nil,
        capacityReport: (@Sendable () throws -> ClusterNodeCapacityReport)? = nil
    ) async throws -> ClusterNodeCapacityReport {
        try await withTransport(workerStore: workerStore, pressureProbe: pressureProbe, capacityReport: capacityReport) { session, timeout, _, _ in
            let report = try await session.readCompatibleCapacity(timeout: timeout)
            try roster.recordWorkerReport(report, authenticatedWorker: .init(
                clusterUUID: authority.clusterUUID, nodeUUID: workerID, certificateGeneration: authority.authorityGeneration,
                authoritySHA256: session.worker.authorityCertificateSHA256, presentedLeaf: .server(session.worker.certificateSHA256)
            ), authority: authority)
            return report
        }
    }

    func installMembership(in store: SQLiteStateStore) throws -> ClusterWorkerAssignmentAuthority {
        let now = Date()
        let issued = try ClusterEnrollmentToken.milliseconds(now)
        let invitation = ClusterEnrollmentInvitation(tokenID: UUID(), clusterUUID: authority.clusterUUID,
            controlNodeUUID: authority.controlNodeUUID, workerNodeUUID: workerID, nodeName: "measured-worker",
            nodeAddress: "127.0.0.1:4431", authoritySHA256: authority.authoritySHA256, authorityGeneration: authority.authorityGeneration,
            issuedAtMilliseconds: issued, expiresAtMilliseconds: issued + ClusterEnrollmentInvitation.lifetimeMilliseconds)
        let membership = ClusterWorkerMembershipRepository(store: store)
        try membership.prepare(invitation) { XCTAssertTrue($0) }
        try membership.install(invitation, membershipEpoch: authority.membershipEpoch, serverSHA256: worker.localIdentity.certificateSHA256,
            clientSHA256: workerClientSHA256, expiresAtMilliseconds: issued + 60_000,
            authorityDER: XCTUnwrap(trust.authorities.first).certificateDER, activateCredentials: {})
        return try .init(clusterUUID: authority.clusterUUID, nodeUUID: workerID, controlNodeUUID: authority.controlNodeUUID,
            caSHA256: authority.authoritySHA256, certificateGeneration: authority.authorityGeneration,
            membershipEpoch: authority.membershipEpoch, controlRelease: HostwrightIdentity.version, expiresAt: now.addingTimeInterval(60))
    }

    func withSession<Result>(
        workerStore: SQLiteStateStore,
        planSlice: (@Sendable (ClusterWorkerPlanSliceRequest, ClusterSessionHandoff) async throws -> String)? = nil,
        planRollingUpdate: (@Sendable (ClusterWorkerRollingUpdatePlanRequest, ClusterSessionHandoff) async throws -> ClusterWorkerRollingUpdatePlan)? = nil,
        prepareRollingUpdate: (@Sendable (
            ClusterWorkerRollingUpdatePrepareRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRollingUpdatePlan)? = nil,
        executeRollingUpdate: (@Sendable (
            ClusterWorkerRollingUpdateExecuteRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRollingUpdateExecuteResult)? = nil,
        executeSlice: (@Sendable (
            ClusterWorkerPlanSliceRequest, String, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerExecuteSliceResult)? = nil,
        deliverReadiness: (@Sendable (ClusterWorkerReadinessDelivery, ClusterSessionHandoff) async throws -> Void)? = nil,
        collectReadiness: (@Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterDependencyFact])? = nil,
        observeReplicas: (@Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterReplicaObservation])? = nil,
        readReplicaLogs: ClusterEnrolledHeartbeat.ReplicaLogsHandler? = nil, executeReplica: ClusterEnrolledHeartbeat.ReplicaExecHandler? = nil,
        collectEvents: (@Sendable (ClusterWorkerEventsQuery, ClusterSessionHandoff, UUID) async throws -> ClusterWorkerEventsReply)? = nil,
        acceptedGeneration: (@Sendable (ClusterWorkerGenerationRequest, ClusterSessionHandoff) async throws -> ClusterWorkerAcceptedGeneration?)? = nil,
        pressureProbe: (any HostPressureProbe)? = nil, workerExchangeTimeout: Duration? = nil,
        serviceStream: ClusterEnrolledHeartbeat.ServiceHandler? = nil,
        stageSecrets: ClusterEnrolledHeartbeat.SecretStageHandler? = nil,
        authorizeSecretInstall: ClusterEnrolledHeartbeat.SecretInstallAuthorizer? = nil,
        prepareImage: (@Sendable (ClusterWorkerImagePullRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void)
            async throws -> RuntimeImageDigestLock)? = nil,
        workerExecutionAudit: (any ControlSecurityAuditRecording)? = nil,
        _ body: (ClusterEnrolledHeartbeat.ControlSession, Duration) async throws -> Result
    ) async throws -> Result {
        try await withTransport(
            workerStore: workerStore, planSlice: planSlice, planRollingUpdate: planRollingUpdate,
            prepareRollingUpdate: prepareRollingUpdate, executeRollingUpdate: executeRollingUpdate, executeSlice: executeSlice,
            deliverReadiness: deliverReadiness, collectReadiness: collectReadiness, observeReplicas: observeReplicas,
            readReplicaLogs: readReplicaLogs, executeReplica: executeReplica, collectEvents: collectEvents,
            acceptedGeneration: acceptedGeneration, pressureProbe: pressureProbe,
            workerExchangeTimeout: workerExchangeTimeout, serviceStream: serviceStream, stageSecrets: stageSecrets,
            authorizeSecretInstall: authorizeSecretInstall, prepareImage: prepareImage, workerExecutionAudit: workerExecutionAudit
        ) { session, timeout, _, _ in
            try await body(session, timeout)
        }
    }

    func withTransport<Result>(
        workerStore: SQLiteStateStore, recordLinkEvents: Bool = false, dialFromRoster controlStore: SQLiteStateStore? = nil,
        planSlice: (@Sendable (ClusterWorkerPlanSliceRequest, ClusterSessionHandoff) async throws -> String)? = nil,
        planRollingUpdate: (@Sendable (ClusterWorkerRollingUpdatePlanRequest, ClusterSessionHandoff) async throws -> ClusterWorkerRollingUpdatePlan)? = nil,
        prepareRollingUpdate: (@Sendable (
            ClusterWorkerRollingUpdatePrepareRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRollingUpdatePlan)? = nil,
        executeRollingUpdate: (@Sendable (
            ClusterWorkerRollingUpdateExecuteRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRollingUpdateExecuteResult)? = nil,
        executeSlice: (@Sendable (
            ClusterWorkerPlanSliceRequest, String, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerExecuteSliceResult)? = nil,
        executeRun: (@Sendable (
            ClusterWorkerRunRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> ClusterWorkerRunJournal.Receipt?)? = nil,
        previewRun: (@Sendable (
            ClusterWorkerRunPreviewRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void
        ) async throws -> String)? = nil,
        deliverReadiness: (@Sendable (ClusterWorkerReadinessDelivery, ClusterSessionHandoff) async throws -> Void)? = nil,
        collectReadiness: (@Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterDependencyFact])? = nil,
        observeReplicas: (@Sendable (ClusterWorkerReadinessCollection, ClusterSessionHandoff) async throws -> [ClusterReplicaObservation])? = nil,
        readReplicaLogs: ClusterEnrolledHeartbeat.ReplicaLogsHandler? = nil, executeReplica: ClusterEnrolledHeartbeat.ReplicaExecHandler? = nil,
        collectEvents: (@Sendable (ClusterWorkerEventsQuery, ClusterSessionHandoff, UUID) async throws -> ClusterWorkerEventsReply)? = nil,
        acceptedGeneration: (@Sendable (ClusterWorkerGenerationRequest, ClusterSessionHandoff) async throws -> ClusterWorkerAcceptedGeneration?)? = nil,
        pressureProbe: (any HostPressureProbe)? = nil, workerExchangeTimeout: Duration? = nil,
        capacityReport: (@Sendable () throws -> ClusterNodeCapacityReport)? = nil,
        serviceStream: ClusterEnrolledHeartbeat.ServiceHandler? = nil,
        stageSecrets: ClusterEnrolledHeartbeat.SecretStageHandler? = nil,
        authorizeSecretInstall: ClusterEnrolledHeartbeat.SecretInstallAuthorizer? = nil,
        prepareImage: (@Sendable (ClusterWorkerImagePullRequest, ClusterSessionHandoff, @escaping @Sendable () throws -> Void)
            async throws -> RuntimeImageDigestLock)? = nil,
        gatewayReadiness: ClusterEnrolledHeartbeat.GatewayReadinessHandler? = nil,
        registerWorkerRelay: ClusterEnrolledHeartbeat.WorkerRelayRegistration? = nil,
        workerExecutionAudit: (any ControlSecurityAuditRecording)? = nil,
        workerCredentialIsCurrent: @escaping @Sendable () -> Bool = { true },
        _ body: (ClusterEnrolledHeartbeat.ControlSession, Duration, ClusterQUICLink, Task<Void, Error>) async throws -> Result
    ) async throws -> Result {
        let timeout = Duration.seconds(5)
        let workerID = self.workerID
        let sampler = ClusterControlCapacitySampler(store: workerStore)
        let epoch = ClusterMembershipEpoch(try XCTUnwrap(UInt64(exactly: authority.membershipEpoch)))
        let (listener, port) = try await ClusterQUICListener.listenLoopbackForTests(adapter: worker)
        var workerTask: Task<Void, Error>?
        let result: Result
        do {
            async let accepted = withQUICTimeout(timeout) {
                var arrivals = listener.links.makeAsyncIterator()
                let next = await arrivals.next()
                return try XCTUnwrap(next)
            }
            let link: ClusterQUICLink
            if let controlStore {
                try controlStore.withValidatedConnection {
                    try $0.run("UPDATE cluster_nodes SET address = ? WHERE node_uuid = ?",
                               bindings: [.text("127.0.0.1:\(port)"), .text(workerID.uuidString.lowercased())])
                }
                let target = try XCTUnwrap(ClusterWorkerEndpointRepository(store: controlStore).activeEndpoints(
                    generation: authority.authorityGeneration, after: nil, limit: 8, now: Date()
                ).first { $0.nodeUUID == workerID })
                let (connected, _) = try await DaemonClusterHeartbeats.connectPinned(
                    target, authority: authority, identity: controlLeaf, trust: trust
                )
                link = connected
            } else {
                link = try await ClusterQUICLink.connect(host: "127.0.0.1", port: port, adapter: control, handshakeTimeout: timeout)
            }
            defer { link.cancel() }
            let servingLink = try await accepted
            defer { servingLink.cancel() }
            guard case .client(let peer) = servingLink.authenticatedPeer else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            let serving = Task {
                try await ClusterEnrolledHeartbeat.serve(
                    on: servingLink, timeout: workerExchangeTimeout ?? timeout, authorityForEpoch: { proposed in
                        guard proposed == epoch else { throw ClusterEnrolledLinkError.unauthorizedPeer }
                        return try ClusterSessionAuthority(
                            clusterID: peer.peer.identity.clusterID, nodeID: peer.peer.identity.nodeID,
                            membershipEpoch: proposed, credentials: ClusterSessionCredentialCatalog([peer.sessionCredential]),
                            credentialGenerationAuthorizer: LiveControlLeaf(peer: peer.peer, isCurrent: workerCredentialIsCurrent)
                        )
                    }, sample: {
                        if let capacityReport { return try capacityReport() }
                        let now = Date()
                        let pressure = pressureProbe.map { probe in
                            SchedulerPressureAuthorityCoordinator(probe: probe, repository: workerStore.schedulerAdmissions, clock: { now })
                        }
                        return try sampler.measure(nodeID: workerID, now: now, pressure: pressure)
                    }, planSlice: planSlice, planRollingUpdate: planRollingUpdate,
                    prepareRollingUpdate: prepareRollingUpdate, executeRollingUpdate: executeRollingUpdate,
                    executeSlice: executeSlice, executeRun: executeRun, previewRun: previewRun,
                    deliverReadiness: deliverReadiness, collectReadiness: collectReadiness, observeReplicas: observeReplicas,
                    readReplicaLogs: readReplicaLogs, executeReplica: executeReplica, collectEvents: collectEvents,
                    acceptedGeneration: acceptedGeneration, prepareImage: prepareImage,
                    stageSecrets: stageSecrets, authorizeSecretInstall: authorizeSecretInstall,
                    serviceStream: serviceStream, gatewayReadiness: gatewayReadiness, registerWorkerRelay: registerWorkerRelay,
                    executionAuditRecorder: workerExecutionAudit, onOrdinaryLinkState: { state, operationUUID in
                        if recordLinkEvents {
                            DaemonClusterHeartbeats.recordWorkerLinkState(state, operationUUID: operationUUID, nodeUUID: workerID, events: workerStore.events)
                        }
                    }
                )
            }
            workerTask = serving
            defer { serving.cancel() }
            let session = try await ClusterEnrolledHeartbeat.establishControl(
                on: link, controlIdentity: control.localIdentity, membershipEpoch: epoch, timeout: timeout
            )
            result = try await body(session, timeout, link, serving)
        } catch {
            _ = await workerTask?.result
            await listener.shutdown()
            throw error
        }
        _ = await workerTask?.result
        await listener.shutdown()
        return result
    }

    private struct LiveControlLeaf: ClusterSessionCredentialGenerationAuthorizing {
        let peer: ClusterCertificatePeer
        var isCurrent: @Sendable () -> Bool = { true }

        func permits(_ credential: ClusterSessionCredential, nowMilliseconds: UInt64) throws -> Bool {
            try isCurrent() && credential == peer.sessionCredential()
                && peer.notValidBeforeMilliseconds <= nowMilliseconds && nowMilliseconds < peer.notValidAfterMilliseconds
        }
    }
}

struct NominalWorkerPressure: HostPressureProbe {
    func sample(at observationTime: Date) -> HostPressureSample {
        HostPressureSample(observedAt: observationTime)
    }
}

private struct MeasuredRosterControlCLI: Sendable {
    private let transport: HostwrightCommandTransportEnvironment

    init(store: SQLiteStateStore, roster: ClusterNodeRepository) throws {
        let subject = "measured-roster-owner"
        let now = ISO8601DateFormatter().string(from: Date())
        let identity = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-measured-roster",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        try store.controlIdentities.bootstrap(ControlPeerIdentityRecord(
            subjectID: subject, userID: UInt32(geteuid()), codeIdentity: identity,
            declaredBySubjectID: subject, declaredAt: now, updatedAt: now
        ))
        try store.rbac.bootstrapDefaultRolesAndOwner(subjectID: subject, timestamp: now)
        let actor = LocalSubject(identifier: subject, userID: UInt32(geteuid()), codeIdentityHash: identity.codeDirectoryHash)
        var environment = CLIEnvironment.live
        environment.clusterNodeRoster = roster
        let commandEnvironment = environment
        let authorization = RBACAuthorizationEngine(repository: store.rbac)
        var transport = HostwrightCommandTransportEnvironment.live
        transport.socketPath = { store.path + ".sock" }
        transport.persistentSend = { _, request in
            let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: commandEnvironment))
            let decision = try authorization.authorize(subject: actor, request: prepared.request, at: Date())
            guard decision.effect == .allow else { throw HostwrightDiagnostic(code: .daemonDenied, message: "Roster read was denied.") }
            return try CLIControlCommandExecutor.execute(prepared: prepared)
        }
        self.transport = transport
    }

    func run<Output: Decodable & Sendable>(_ arguments: [String], as output: Output.Type) async throws -> Output {
        let result = await Task.detached { [transport] in
            HostwrightCommandRunner.run(arguments: arguments, environment: transport)
        }.value
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        return try JSONDecoder().decode(output, from: Data(result.standardOutput.utf8))
    }
}
