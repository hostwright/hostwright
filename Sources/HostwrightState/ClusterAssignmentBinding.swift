import Foundation

public struct ClusterAssignmentBinding: Codable, Equatable, Sendable {
    public let assignmentUUID: UUID
    public let projectUUID: UUID
    public let generation: Int64
    public let fencingToken: UUID
    public let manifestSHA256: String
    public let placementMapSHA256: String
    public let nodePlanSHA256: String

    public init(
        assignmentUUID: UUID, projectUUID: UUID, generation: Int64, fencingToken: UUID,
        manifestSHA256: String, placementMapSHA256: String, nodePlanSHA256: String
    ) throws {
        guard generation > 0, [manifestSHA256, placementMapSHA256, nodePlanSHA256].allSatisfy({
            $0.wholeMatch(of: /[0-9a-f]{64}/) != nil
        }) else { throw ClusterAssignmentStateError.invalidBinding }
        self.assignmentUUID = assignmentUUID
        self.projectUUID = projectUUID
        self.generation = generation
        self.fencingToken = fencingToken
        self.manifestSHA256 = manifestSHA256
        self.placementMapSHA256 = placementMapSHA256
        self.nodePlanSHA256 = nodePlanSHA256
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            assignmentUUID: fields.decode(UUID.self, forKey: .assignmentUUID),
            projectUUID: fields.decode(UUID.self, forKey: .projectUUID),
            generation: fields.decode(Int64.self, forKey: .generation),
            fencingToken: fields.decode(UUID.self, forKey: .fencingToken),
            manifestSHA256: fields.decode(String.self, forKey: .manifestSHA256),
            placementMapSHA256: fields.decode(String.self, forKey: .placementMapSHA256),
            nodePlanSHA256: fields.decode(String.self, forKey: .nodePlanSHA256)
        )
    }
}

public enum ClusterAssignmentStateError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case schemaUnavailable, invalidAuthority, invalidBinding, staleAssignment, conflictingReplay
}
