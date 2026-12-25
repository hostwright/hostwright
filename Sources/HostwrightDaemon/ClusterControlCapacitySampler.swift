import Darwin
import Foundation
import HostwrightCore
import HostwrightScheduler
import HostwrightState

struct ClusterControlCapacitySampler: Sendable {
    // Preserve the node namespace used by existing standalone leases.
    static let standaloneNodeID = UUID(uuidString: HostwrightResourceUUID.legacy(
        kind: "scheduler-node", identifier: "local-mac"
    ))!

    private let roster: ClusterNodeRepository
    private let admissions: SchedulerAdmissionRepository

    init(store: SQLiteStateStore) {
        roster = ClusterNodeRepository(store: store)
        admissions = store.schedulerAdmissions
    }

    func sample(now: Date = Date()) throws {
        guard let identity = try roster.localControlIdentity() else { return }
        let report = try measure(nodeID: identity.nodeUUID, now: now)
        try roster.recordLocalControlReport(report, identity: identity, now: now)
    }

    // Heartbeats and worker admission can race to publish local host pressure.
    // Retry only the measurement, never the assignment or a runtime effect.
    static func sampleWorker(
        store: SQLiteStateStore, measure: () throws -> ClusterNodeCapacityReport
    ) throws -> ClusterNodeCapacityReport {
        try StateUpgradeService(store: store).withBoundedStateAccessWait(lockWaitMilliseconds: 1_000) {
            try Task.checkCancellation()
            do {
                return try measure()
            } catch SchedulerPressureAuthorityError.staleGeneration {
                // A concurrent heartbeat or admission can advance pressure after the sampler reads it.
                // Measure again once, including the new generation and observation time.
                try Task.checkCancellation()
                return try measure()
            }
        }
    }

    func measure(
        nodeID: UUID, now: Date = Date(), pressure: SchedulerPressureAuthorityCoordinator? = nil
    ) throws -> ClusterNodeCapacityReport {
        let measured = try Self.hostCapacity()
        let prior = try admissions.nodeCapacity(nodeID: nodeID)
        let capacity: SchedulerNodeCapacitySnapshot
        if let prior, prior.capacity == measured {
            capacity = prior
        } else {
            let previousGeneration = prior?.generation ?? 0
            guard previousGeneration < Int64.max else {
                throw SchedulerAdmissionError.invalidBinding(field: "local-capacity-generation")
            }
            capacity = try admissions.recordNodeCapacity(snapshot: SchedulerNodeCapacitySnapshot(
                nodeID: nodeID, capacity: measured, generation: previousGeneration + 1,
                observedAt: ISO8601DateFormatter().string(from: now)
            ))
        }

        let coordinator = pressure ?? SchedulerPressureAuthorityCoordinator(
            probe: SchedulerMacOSHostPressureProbe(), repository: admissions, clock: { now }
        )
        _ = try coordinator.refresh(nodeIDs: [nodeID])
        guard let pressure = try admissions.hostPressure(nodeID: nodeID) else {
            throw SchedulerAdmissionError.staleInput(field: "local-pressure")
        }
        return try ClusterNodeCapacityReport(capacity: capacity, pressure: pressure)
    }

    private static func hostCapacity() throws -> ResourceVector {
        var processors: Int32 = 0
        var processorSize = MemoryLayout.size(ofValue: processors)
        var memory: UInt64 = 0
        var memorySize = MemoryLayout.size(ofValue: memory)
        guard sysctlbyname("hw.logicalcpu", &processors, &processorSize, nil, 0) == 0,
              processorSize == MemoryLayout.size(ofValue: processors), processors > 1,
              sysctlbyname("hw.memsize", &memory, &memorySize, nil, 0) == 0,
              memorySize == MemoryLayout.size(ofValue: memory), memory <= UInt64(Int64.max) else {
            throw SchedulerAdmissionError.invalidBinding(field: "local-host-capacity")
        }
        let reserve = max(2 * 1_024 * 1_024 * 1_024, memory / 4)
        guard memory > reserve else { throw SchedulerAdmissionError.invalidBinding(field: "local-host-capacity") }
        return try ResourceVector(["cpu": Int64(processors - 1), "memory": Int64(memory - reserve)])
    }
}
