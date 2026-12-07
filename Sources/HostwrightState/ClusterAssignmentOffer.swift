import Foundation

package struct ClusterAssignmentOffer: Codable, Equatable, Sendable {
    package let assignmentUUID: UUID
    package let projectUUID: UUID
    package let generation: Int64
    package let fencingToken: UUID
    package let inputs: ClusterAssignmentRecoveryInputs

    package init(
        assignmentUUID: UUID, projectUUID: UUID, generation: Int64, fencingToken: UUID,
        inputs: ClusterAssignmentRecoveryInputs
    ) throws {
        guard generation > 0 else { throw ClusterAssignmentStateError.invalidBinding }
        self.assignmentUUID = assignmentUUID
        self.projectUUID = projectUUID
        self.generation = generation
        self.fencingToken = fencingToken
        self.inputs = inputs
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            assignmentUUID: fields.decode(UUID.self, forKey: .assignmentUUID),
            projectUUID: fields.decode(UUID.self, forKey: .projectUUID),
            generation: fields.decode(Int64.self, forKey: .generation),
            fencingToken: fields.decode(UUID.self, forKey: .fencingToken),
            inputs: fields.decode(ClusterAssignmentRecoveryInputs.self, forKey: .inputs)
        )
    }

    package func confirmed(nodePlanSHA256: String) throws -> ClusterAssignmentBinding {
        try ClusterAssignmentBinding(
            assignmentUUID: assignmentUUID, projectUUID: projectUUID, generation: generation, fencingToken: fencingToken,
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256, nodePlanSHA256: nodePlanSHA256
        )
    }
}

package struct ClusterAssignmentPlanningInput: Sendable {
    package let assignmentUUID: UUID
    package let projectUUID: UUID
    package let generation: Int64
    package let fencingToken: UUID
    package let inputs: ClusterAssignmentRecoveryInputs
    package let nodeUUID: UUID
    package let controlNodeUUID: UUID
    package let operationUUID: UUID

    package init(accepted: ClusterAcceptedAssignment) {
        assignmentUUID = accepted.binding.assignmentUUID
        projectUUID = accepted.binding.projectUUID
        generation = accepted.binding.generation
        fencingToken = accepted.binding.fencingToken
        inputs = accepted.inputs
        nodeUUID = accepted.nodeUUID
        controlNodeUUID = accepted.controlNodeUUID
        operationUUID = accepted.clusterOperationUUID
    }

    init(offer: ClusterAssignmentOffer, operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority) {
        assignmentUUID = offer.assignmentUUID
        projectUUID = offer.projectUUID
        generation = offer.generation
        fencingToken = offer.fencingToken
        inputs = offer.inputs
        nodeUUID = authority.nodeUUID
        controlNodeUUID = authority.controlNodeUUID
        self.operationUUID = operationUUID
    }

    package init(controlOffer offer: ClusterAssignmentOffer, operationUUID: UUID, authority: ClusterWorkerRemovalAuthority) {
        assignmentUUID = offer.assignmentUUID
        projectUUID = offer.projectUUID
        generation = offer.generation
        fencingToken = offer.fencingToken
        inputs = offer.inputs
        nodeUUID = authority.controlNodeUUID
        controlNodeUUID = authority.controlNodeUUID
        self.operationUUID = operationUUID
    }
}
