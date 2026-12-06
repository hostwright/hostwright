import Foundation

package struct ClusterWorkerAcceptedGeneration: Codable, Equatable, Sendable {
    package let projectUUID: UUID
    package let assignmentUUID: UUID
    package let generation: Int64
    package let fencingToken: UUID
    package let operationUUID: UUID
    package let nodePlanSHA256: String
    package let recoveryGroupUUID: UUID?

    package init(
        projectUUID: UUID, assignmentUUID: UUID, generation: Int64, fencingToken: UUID,
        operationUUID: UUID, nodePlanSHA256: String, recoveryGroupUUID: UUID?
    ) throws {
        guard generation > 0, nodePlanSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        self.projectUUID = projectUUID
        self.assignmentUUID = assignmentUUID
        self.generation = generation
        self.fencingToken = fencingToken
        self.operationUUID = operationUUID
        self.nodePlanSHA256 = nodePlanSHA256
        self.recoveryGroupUUID = recoveryGroupUUID
    }

    package func matches(_ binding: ClusterAssignmentBinding, operationUUID: UUID) -> Bool {
        projectUUID == binding.projectUUID && assignmentUUID == binding.assignmentUUID && generation == binding.generation
            && fencingToken == binding.fencingToken && self.operationUUID == operationUUID && nodePlanSHA256 == binding.nodePlanSHA256
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(projectUUID: fields.decode(UUID.self, forKey: .projectUUID),
                      assignmentUUID: fields.decode(UUID.self, forKey: .assignmentUUID),
                      generation: fields.decode(Int64.self, forKey: .generation),
                      fencingToken: fields.decode(UUID.self, forKey: .fencingToken),
                      operationUUID: fields.decode(UUID.self, forKey: .operationUUID),
                      nodePlanSHA256: fields.decode(String.self, forKey: .nodePlanSHA256),
                      recoveryGroupUUID: fields.decodeIfPresent(UUID.self, forKey: .recoveryGroupUUID))
    }
}
