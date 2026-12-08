import Foundation
import HostwrightCore

package struct ClusterSecretBindingScope: Codable, Equatable, Sendable {
    package let assignmentUUID: UUID
    package let projectUUID: UUID
    package let nodeUUID: UUID
    package let workloadUUID: UUID
    package let generation: Int
    package let serviceName: String
    package let name: String
    package let bindingUUID: UUID

    package init(
        assignmentUUID: UUID, projectUUID: UUID, nodeUUID: UUID, workloadUUID: UUID,
        generation: Int, serviceName: String, name: String
    ) throws {
        guard generation > 0, serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil,
              name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]{0,127}/) != nil else {
            throw ClusterSecretBindingError.invalidScope
        }
        self.assignmentUUID = assignmentUUID
        self.projectUUID = projectUUID
        self.nodeUUID = nodeUUID
        self.workloadUUID = workloadUUID
        self.generation = generation
        self.serviceName = serviceName
        self.name = name
        let identity = [
            assignmentUUID.uuidString, projectUUID.uuidString, nodeUUID.uuidString, workloadUUID.uuidString,
            String(generation), serviceName, name
        ].joined(separator: "|")
        guard let binding = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "cluster-secret-binding", identifier: identity)) else {
            throw ClusterSecretBindingError.invalidScope
        }
        self.bindingUUID = binding
    }

    private enum CodingKeys: String, CodingKey {
        case assignmentUUID, projectUUID, nodeUUID, workloadUUID, generation, serviceName, name
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            assignmentUUID: fields.decode(UUID.self, forKey: .assignmentUUID),
            projectUUID: fields.decode(UUID.self, forKey: .projectUUID),
            nodeUUID: fields.decode(UUID.self, forKey: .nodeUUID),
            workloadUUID: fields.decode(UUID.self, forKey: .workloadUUID),
            generation: fields.decode(Int.self, forKey: .generation),
            serviceName: fields.decode(String.self, forKey: .serviceName),
            name: fields.decode(String.self, forKey: .name)
        )
    }
}

package enum ClusterSecretBindingError: Error, Equatable, Sendable, StateTransactionPreservedError {
    case invalidScope, bindingMismatch, missing, revoked, valueConflict
}
