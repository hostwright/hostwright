import Foundation
import HostwrightRuntime

package struct ClusterRunRemovalProof: Codable, Equatable, Sendable {
    package struct Reference: Codable, Equatable, Hashable, Sendable {
        package struct NativeScope: Codable, Equatable, Hashable, Sendable {
            package let projectName: String
            package let serviceName: String
            package let capabilitySHA256: String
            package let dispatchDeadlineMilliseconds: Int64

            package init(projectName: String, serviceName: String, capabilitySHA256: String, dispatchDeadlineMilliseconds: Int64) {
                self.projectName = projectName
                self.serviceName = serviceName
                self.capabilitySHA256 = capabilitySHA256
                self.dispatchDeadlineMilliseconds = dispatchDeadlineMilliseconds
            }

            var isValid: Bool {
                projectName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil
                    && serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil
                    && capabilitySHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil
                    && dispatchDeadlineMilliseconds > 0
            }
        }

        package let projectUUID: UUID
        package let operationUUID: UUID
        package let confirmationSHA256: String

        package let nativeScope: NativeScope?

        package init(projectUUID: UUID, operationUUID: UUID, confirmationSHA256: String, nativeScope: NativeScope? = nil) {
            self.projectUUID = projectUUID
            self.operationUUID = operationUUID
            self.confirmationSHA256 = confirmationSHA256
            self.nativeScope = nativeScope
        }

        var receiptKey: Self { .init(projectUUID: projectUUID, operationUUID: operationUUID, confirmationSHA256: confirmationSHA256) }

        package var nativeResourceIdentifier: String? {
            nativeScope.map {
                ClusterWorkerRunIntent.identity(operationUUID: operationUUID, projectName: $0.projectName, serviceName: $0.serviceName)
                    .managedResourceIdentifier
            }
        }
    }

    package struct Run: Codable, Equatable, Sendable {
        package let reference: Reference
        package let receipt: ClusterWorkerRunJournal.Receipt

        package init(reference: Reference, receipt: ClusterWorkerRunJournal.Receipt) {
            self.reference = reference
            self.receipt = receipt
        }
    }

    package let removalUUID: UUID
    package let workerUUID: UUID
    package let removalSHA256: String
    package let runs: [Run]

    package init(removal: ClusterWorkerRemovalIntent, runs: [Run]) throws {
        self.init(removalUUID: removal.id, workerUUID: removal.workerUUID, removalSHA256: try removal.proofSHA256(), runs: runs)
        try requireRemoval(removal)
    }

    init(removalUUID: UUID, workerUUID: UUID, removalSHA256: String, runs: [Run]) {
        self.removalUUID = removalUUID
        self.workerUUID = workerUUID
        self.removalSHA256 = removalSHA256
        self.runs = runs.sorted { $0.reference.operationUUID.uuidString < $1.reference.operationUUID.uuidString }
    }

    package static func requireSortedReferences(_ references: [Reference]) throws {
        let operations = references.map { $0.operationUUID.uuidString }
        guard references.count <= RuntimeInventoryLimits.maximumContainers, operations == operations.sorted(),
              Set(operations).count == operations.count,
              references.allSatisfy({ $0.confirmationSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil && ($0.nativeScope?.isValid ?? true) }) else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
    }

    package func requireRequestedRuns(_ references: [Reference]) throws {
        try Self.requireSortedReferences(references)
        guard Set(runs.map(\.reference)).isSubset(of: Set(references)) else { throw ClusterWorkerRemovalError.invalidRecord }
    }

    package func requireRemoval(_ removal: ClusterWorkerRemovalIntent) throws {
        try removal.validate()
        guard removalUUID == removal.id, workerUUID == removal.workerUUID, removalSHA256 == (try removal.proofSHA256()) else {
            throw ClusterWorkerRemovalError.invalidRecord
        }
        try Self.requireSortedReferences(runs.map(\.reference))
    }
}
