import Crypto
import Foundation
import HostwrightControlPlane
import HostwrightManifest
import HostwrightRegistry

package struct ClusterDelegatedImageTrust: Codable, Equatable, Sendable {
    let assignmentUUID: UUID
    let projectUUID: UUID
    let generation: Int64
    let manifestSHA256: String
    let nodeUUID: UUID
    let controlNodeUUID: UUID
    let clusterOperationUUID: UUID
    package let verification: ImageTrustVerificationRecord
    let trustedRootSHA256: String?
    let authorityMaterialSHA256: [String: String]

    package init(
        assignment: ClusterAssignmentBinding, nodeUUID: UUID, controlNodeUUID: UUID, clusterOperationUUID: UUID,
        verification: ImageTrustVerificationRecord, material: ImageTrustPolicyMaterial
    ) {
        self.init(assignmentUUID: assignment.assignmentUUID, projectUUID: assignment.projectUUID, generation: assignment.generation,
                  manifestSHA256: assignment.manifestSHA256, nodeUUID: nodeUUID, controlNodeUUID: controlNodeUUID,
                  clusterOperationUUID: clusterOperationUUID, verification: verification, material: material)
    }

    package init(
        offer: ClusterAssignmentOffer, nodeUUID: UUID, controlNodeUUID: UUID, clusterOperationUUID: UUID,
        verification: ImageTrustVerificationRecord, material: ImageTrustPolicyMaterial
    ) {
        self.init(assignmentUUID: offer.assignmentUUID, projectUUID: offer.projectUUID, generation: offer.generation,
                  manifestSHA256: offer.inputs.manifestSHA256, nodeUUID: nodeUUID, controlNodeUUID: controlNodeUUID,
                  clusterOperationUUID: clusterOperationUUID, verification: verification, material: material)
    }

    private init(
        assignmentUUID: UUID, projectUUID: UUID, generation: Int64, manifestSHA256: String,
        nodeUUID: UUID, controlNodeUUID: UUID, clusterOperationUUID: UUID,
        verification: ImageTrustVerificationRecord, material: ImageTrustPolicyMaterial
    ) {
        self.assignmentUUID = assignmentUUID
        self.projectUUID = projectUUID
        self.generation = generation
        self.manifestSHA256 = manifestSHA256
        self.nodeUUID = nodeUUID
        self.controlNodeUUID = controlNodeUUID
        self.clusterOperationUUID = clusterOperationUUID
        self.verification = verification
        trustedRootSHA256 = material.trustedRootSHA256
        authorityMaterialSHA256 = material.authorityMaterialSHA256
    }
}

package struct ClusterDelegatedImageTrustBundle: Codable, Equatable, Sendable {
    static let maximumRecords = 4_096
    package let policySHA256: String
    package let records: [ClusterDelegatedImageTrust]

    package init(policySHA256: String, records: [ClusterDelegatedImageTrust]) {
        self.policySHA256 = policySHA256
        self.records = records
    }

    package func validate() throws {
        guard policySHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil, (1...Self.maximumRecords).contains(records.count),
              Set(records.map(\.verification.serviceName)).count == records.count else {
            throw ClusterDelegatedImageTrustError.insufficientEvidence
        }
    }
}

package enum ClusterDelegatedImageTrustError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case bindingMismatch, insufficientEvidence, conflictingReplay
}

package struct ClusterWorkerImageTrustScope: Sendable {
    let assignment: ClusterAcceptedAssignment
    private let projectID: String
    private let policy: ImageTrustVerificationPolicy
    private let services: Set<String>
    fileprivate let expectedPolicySHA256: String?
    private static let noRootSHA256 = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()

    package init(assignment: ClusterAcceptedAssignment, expectedPolicySHA256: String? = nil) throws {
        let binding = assignment.binding
        try assignment.inputs.requireMatching(binding)
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        let placements = try JSONDecoder().decode(
            StoredPlacementMap.self, from: Data(assignment.inputs.canonicalPlacementMapJSON.utf8)
        )
        guard assignment.nodeUUID != assignment.controlNodeUUID, placements.projectUUID == binding.projectUUID,
              let project = manifest.project else { throw ClusterDelegatedImageTrustError.bindingMismatch }
        guard let source = manifest.imageTrust else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
        let localServices = Set(placements.replicas.lazy.filter { $0.nodeUUID == assignment.nodeUUID }.map(\.serviceName))
        guard !localServices.isEmpty, localServices.isSubset(of: Set(manifest.services.map(\.name))) else {
            throw ClusterDelegatedImageTrustError.bindingMismatch
        }
        self.assignment = assignment
        projectID = "project-\(project)"
        policy = try ManifestImageTrustPolicy.make(from: source)
        services = localServices
        self.expectedPolicySHA256 = expectedPolicySHA256
    }

    func requireService(_ service: String, digest: String) throws {
        guard services.contains(service), digest.utf8.count == 71,
              digest.wholeMatch(of: /sha256:[a-f0-9]{64}/) != nil else {
            throw ClusterDelegatedImageTrustError.bindingMismatch
        }
    }

    func requireBinding(
        _ record: ClusterDelegatedImageTrust, service: String, digest: String
    ) throws {
        try requireService(service, digest: digest)
        let binding = assignment.binding
        let verification = record.verification
        guard record.assignmentUUID == binding.assignmentUUID, record.projectUUID == binding.projectUUID,
              record.generation == binding.generation, record.manifestSHA256 == binding.manifestSHA256,
              record.nodeUUID == assignment.nodeUUID, record.controlNodeUUID == assignment.controlNodeUUID,
              record.clusterOperationUUID == assignment.clusterOperationUUID,
              verification.projectID == projectID, verification.serviceName == service,
              verification.descriptorDigest == digest else {
            throw ClusterDelegatedImageTrustError.bindingMismatch
        }
    }

    package func require(
        _ record: ClusterDelegatedImageTrust, service: String, digest: String, now: Date
    ) throws {
        try requireBinding(record, service: service, digest: digest)
        let verification = record.verification
        let material = try ImageTrustPolicyMaterial.binding(
            policy: policy, trustedRootSHA256: record.trustedRootSHA256, authorityMaterialSHA256: record.authorityMaterialSHA256
        )
        let active = Set(policy.authorities.filter { authority in
            (authority.notBefore.map { now >= $0 } ?? true) && (authority.notAfter.map { now <= $0 } ?? true)
                && (authority.revokedAt.map { now < $0 } ?? true)
        }.map(\.id))
        let matched = Set(verification.matchedAuthorityIDs)
        guard expectedPolicySHA256.map({ $0 == material.policySHA256 }) ?? true,
              verification.policySHA256 == material.policySHA256,
              verification.trustedRootSHA256 == (material.trustedRootSHA256 ?? Self.noRootSHA256),
              verification.outcome == ImageTrustVerificationOutcome.passed.rawValue, verification.exceptionID == nil,
              verification.threshold == policy.threshold, matched.count >= policy.threshold,
              matched.count == verification.matchedAuthorityIDs.count, matched.isSubset(of: active),
              verification.evidenceGraphSHA256.utf8.count == 64,
              verification.evidenceGraphSHA256.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
            throw ClusterDelegatedImageTrustError.insufficientEvidence
        }
    }
}

package struct ClusterDelegatedImageTrustRepository: Sendable {
    private static let maximumRecordBytes = 16_384
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func receiveFromControl(
        _ records: [ClusterDelegatedImageTrust], scope: ClusterWorkerImageTrustScope, now: Date = Date()
    ) throws {
        guard records.count <= ClusterDelegatedImageTrustBundle.maximumRecords else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try scope.assignment.requireCurrent(on: connection)
                try receiveFromControl(records, scope: scope, now: now, on: connection)
            }
        }
    }

    func receiveFromControl(
        _ records: [ClusterDelegatedImageTrust], scope: ClusterWorkerImageTrustScope, now: Date, on connection: SQLiteConnection, requireExisting: Bool = false
    ) throws {
        for record in records {
            let service = record.verification.serviceName
            let digest = record.verification.descriptorDigest
            if requireExisting {
                try scope.requireBinding(record, service: service, digest: digest)
                guard record.verification.policySHA256 == scope.expectedPolicySHA256 else {
                    throw ClusterDelegatedImageTrustError.bindingMismatch
                }
            } else {
                try scope.require(record, service: service, digest: digest, now: now)
            }
            let bytes = try ControlPlaneCanonicalJSON.encode(record)
            guard bytes.count <= Self.maximumRecordBytes else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
            let text = String(decoding: bytes, as: UTF8.self)
            let key = key(assignment: scope.assignment, service: service, digest: digest)
            if let previous = try read(key, on: connection) {
                guard previous == text else { throw ClusterDelegatedImageTrustError.conflictingReplay }
            } else {
                guard !requireExisting else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
                try connection.run(
                    """
                    INSERT INTO cluster_delegated_image_trust (assignment_uuid, service_name, descriptor_digest, record_json)
                    VALUES (?, ?, ?, ?)
                    """,
                    bindings: key + [.text(text)]
                )
            }
        }
    }

    package func requireVerified(
        scope: ClusterWorkerImageTrustScope, service: String, descriptorDigest: String, now: Date = Date()
    ) throws {
        try scope.requireService(service, digest: descriptorDigest)
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try scope.assignment.requireCurrent(on: connection)
                let key = key(assignment: scope.assignment, service: service, digest: descriptorDigest)
                guard let text = try read(key, on: connection), text.utf8.count <= Self.maximumRecordBytes else {
                    throw ClusterDelegatedImageTrustError.insufficientEvidence
                }
                let record = try JSONDecoder().decode(ClusterDelegatedImageTrust.self, from: Data(text.utf8))
                try scope.require(record, service: service, digest: descriptorDigest, now: now)
            }
        }
    }

    private func key(assignment: ClusterAcceptedAssignment, service: String, digest: String) -> [SQLiteValue] {
        [.text(assignment.binding.assignmentUUID.uuidString.lowercased()), .text(service), .text(digest)]
    }

    private func read(_ key: [SQLiteValue], on connection: SQLiteConnection) throws -> String? {
        try connection.query(
            """
            SELECT record_json FROM cluster_delegated_image_trust
            WHERE assignment_uuid = ? AND service_name = ? AND descriptor_digest = ?
            """,
            bindings: key
        ).first?.first ?? nil
    }
}
