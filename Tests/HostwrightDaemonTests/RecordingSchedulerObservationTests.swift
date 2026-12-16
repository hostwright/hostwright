#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
@testable import HostwrightCLI
@testable import HostwrightDaemon
import HostwrightRuntime
import HostwrightState
import XCTest

final class RecordingSchedulerObservationTests: XCTestCase {
    func testOnlyMatchingRecordedStopReleasesTheCommittedReservation() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try LocalAuthorityFixture(
            directory: home, manifestText: LocalAuthorityFixture.manifestText, commitReservation: false
        )
        let binding = fixture.binding
        let runtime = HostwrightTestRecordingRuntime(homeDirectory: home, useLifecycleBinding: true)
        let capability = try await runtime.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: binding.projectName, serviceName: binding.serviceName)
        let desired = DesiredRuntimeService(identity: identity, image: "local/api@sha256:" + String(repeating: "a", count: 64))
        func execute(_ kind: PlannedRuntimeActionKind, fence: String, witness: RuntimeStopWitness? = nil) async throws {
            let context = RuntimeMutationContext(
                providerID: .appleContainerCLI, capabilitySHA256: capability.canonicalSHA256,
                operationID: UUID().uuidString.lowercased(), resourceUUID: binding.resourceUUID,
                resourceGeneration: 1, projectResourceUUID: binding.projectUUID, projectGeneration: 1,
                providerGeneration: 1, fencingToken: fence
            )
            _ = try await runtime.execute(.init(
                kind: kind, identity: identity, resourceIdentifier: binding.resourceIdentifier,
                isDestructive: kind == .stop || kind == .remove, stopWitness: witness, summary: kind.rawValue, desiredService: desired
            ), confirmation: .init(confirmed: true, reason: "rehearsal", context: context))
        }
        func reconcile(_ inventory: RuntimeInventory, start: Bool = false, stop: RecordedSchedulerStop? = nil) throws {
            try LifecycleSchedulerSession.reconcile(
                store: fixture.store, projectUUID: binding.projectUUID, providerID: .appleContainerCLI,
                inventory: inventory, resourceUUID: binding.resourceUUID, allowRecording: start, recordedStop: stop
            )
        }
        let repository = fixture.store.schedulerAdmissions
        try await execute(.create, fence: binding.fencingToken)
        try await execute(.start, fence: binding.fencingToken)
        let running = try await runtime.inventory()
        try reconcile(running)
        XCTAssertEqual(try repository.activeReservations().first?.status, .pending)
        try reconcile(running, start: true)
        XCTAssertEqual(try repository.activeReservations().first?.status, .committed)

        let fence = UUID().uuidString.lowercased()
        let stop = RecordedSchedulerStop(before: running, fence: fence)
        let instance = try XCTUnwrap(running.containers.first?.runtimeID)
        let witness = RuntimeStopWitness(runtimeInstanceID: instance, sourceFencingToken: binding.fencingToken)
        try await execute(.stop, fence: fence, witness: witness)
        let stopped = try await runtime.inventory()
        try LifecycleSchedulerSession.reconcile(
            store: fixture.store, projectUUID: binding.projectUUID, providerID: .appleContainerCLI,
            inventory: stopped, resourceUUID: UUID().uuidString.lowercased(), recordedStop: stop
        )
        XCTAssertEqual(try repository.activeReservations().count, 1)
        try reconcile(stopped)
        try reconcile(stopped, stop: .init(before: running, fence: binding.fencingToken))
        try reconcile(stopped, stop: .init(before: stopped, fence: fence))
        XCTAssertEqual(try repository.activeReservations().count, 1)
        try await execute(.remove, fence: fence)
        try reconcile(await runtime.inventory(), stop: stop)
        XCTAssertEqual(try repository.activeReservations().count, 1)
        try reconcile(stopped, stop: stop)
        XCTAssertTrue(try repository.activeReservations().isEmpty)
    }
}
#endif
