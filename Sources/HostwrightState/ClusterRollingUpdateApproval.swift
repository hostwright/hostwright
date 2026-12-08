import Crypto
import Foundation
import HostwrightControlPlane

package struct ClusterRollingUpdateApproval: Codable, Equatable, Sendable {
    package struct Target: Codable, Equatable, Sendable {
        package struct Placement: Codable, Equatable, Sendable {
            package let serviceName: String
            package let replicaIndex: Int
            package let nodeUUID: UUID
            package let epoch: Int64

            package init(serviceName: String, replicaIndex: Int, nodeUUID: UUID, epoch: Int64) {
                self.serviceName = serviceName
                self.replicaIndex = replicaIndex
                self.nodeUUID = nodeUUID
                self.epoch = epoch
            }

            package func identifier(projectUUID: UUID) -> String {
                ClusterOwnershipPlacement.identifier(projectUUID: projectUUID, service: serviceName,
                    replicaIndex: replicaIndex, nodeUUID: nodeUUID, epoch: epoch)
            }
        }

        package let placement: Placement
        package let assignment: ClusterAssignmentBinding
        package let serverSHA256: String?
        package let controlPreparationSHA256: String?
        package let workerPlanSHA256: String
        package let previousResourceUUID: UUID
        package let replacementResourceUUID: UUID

        package init(
            placement: Placement, assignment: ClusterAssignmentBinding, serverSHA256: String?, workerPlanSHA256: String,
            previousResourceUUID: UUID, replacementResourceUUID: UUID, controlPreparationSHA256: String? = nil
        ) {
            self.placement = placement
            self.assignment = assignment
            self.serverSHA256 = serverSHA256
            self.controlPreparationSHA256 = controlPreparationSHA256
            self.workerPlanSHA256 = workerPlanSHA256
            self.previousResourceUUID = previousResourceUUID
            self.replacementResourceUUID = replacementResourceUUID
        }
    }

    private static let label = "hostwright-cluster-rolling-update-approval-v1"
    private let domain: String
    private struct Authority: Codable, Equatable, Sendable {
        let clusterUUID: UUID
        let controlNodeUUID: UUID
        let membershipEpoch: Int64
        let certificateGeneration: Int64
        let authoritySHA256: String

        init(_ authority: ClusterWorkerRemovalAuthority) {
            clusterUUID = authority.clusterUUID
            controlNodeUUID = authority.controlNodeUUID
            membershipEpoch = authority.membershipEpoch
            certificateGeneration = authority.authorityGeneration
            authoritySHA256 = authority.authoritySHA256
        }
    }

    private let authority: Authority
    package let projectUUID: UUID
    package let baseOperationUUID: UUID
    package let baseClusterPlanSHA256: String
    package let desiredManifestSHA256: String
    package let subjectID: String
    package let timeoutSeconds: Int
    package let parallelism: Int
    package let targets: [Target]
    package let operatorGeneration: Int
    package let replacesExpiredApprovalSHA256: String?

    package init(
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, desiredManifestSHA256: String,
        subjectID: String, operatorGeneration: Int, timeoutSeconds: Int, parallelism: Int, targets: [Target],
        replacesExpiredApprovalSHA256: String? = nil
    ) throws {
        domain = Self.label
        self.authority = Authority(authority)
        projectUUID = operation.projectUUID
        baseOperationUUID = operation.operationUUID
        baseClusterPlanSHA256 = operation.planSHA256
        self.desiredManifestSHA256 = desiredManifestSHA256
        self.subjectID = subjectID
        self.timeoutSeconds = timeoutSeconds
        self.parallelism = parallelism
        self.operatorGeneration = operatorGeneration
        self.replacesExpiredApprovalSHA256 = replacesExpiredApprovalSHA256
        self.targets = targets.sorted {
            $0.placement.identifier(projectUUID: operation.projectUUID) < $1.placement.identifier(projectUUID: operation.projectUUID)
        }
        try requireScope(operation, authority: authority)
    }

    package func sha256() throws -> String {
        SHA256.hash(data: try ControlPlaneCanonicalJSON.encode(self)).map { String(format: "%02x", $0) }.joined()
    }

    func requireScope(_ operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority) throws {
        let placements = targets.map { $0.placement.identifier(projectUUID: projectUUID) }
        guard domain == Self.label, self.authority == Authority(authority), authority.membershipEpoch > 0,
              projectUUID == operation.projectUUID, baseOperationUUID == operation.operationUUID,
              baseClusterPlanSHA256 == operation.planSHA256, operation.options.matches(authority),
              operatorGeneration > 0,
              operation.outcomes.values.allSatisfy({ $0.status == .executed }),
              (1...300).contains(timeoutSeconds), (1...32).contains(parallelism), (1...parallelism).contains(targets.count),
              (1...256).contains(subjectID.utf8.count), subjectID.rangeOfCharacter(from: .controlCharacters) == nil,
              Self.isDigest(desiredManifestSHA256),
              replacesExpiredApprovalSHA256.map(Self.isDigest) ?? true,
              desiredManifestSHA256 != operation.inputs.manifestSHA256, placements == placements.sorted(),
              Set(placements).count == targets.count, Set(targets.map(\.previousResourceUUID)).count == targets.count,
              Set(targets.map(\.replacementResourceUUID)).count == targets.count,
              Set(targets.map(\.previousResourceUUID)).isDisjoint(with: targets.map(\.replacementResourceUUID)),
              targets.allSatisfy({ target in
                  target.placement.epoch > 0
                      && target.placement.replicaIndex >= 0
                      && target.placement.serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil
                      && operation.assignments[target.placement.nodeUUID] == target.assignment
                      && (target.placement.nodeUUID == authority.controlNodeUUID
                          ? target.serverSHA256 == nil && target.controlPreparationSHA256.map(Self.isDigest) == true
                          : target.controlPreparationSHA256 == nil && target.serverSHA256.map(Self.isDigest) == true)
                      && Self.isDigest(target.workerPlanSHA256)
              }) else { throw ClusterDisruptionPermitError.invalidScope }
    }

    private static func isDigest(_ value: String) -> Bool { value.wholeMatch(of: /[a-f0-9]{64}/) != nil }
}
