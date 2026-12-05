import Foundation
import HostwrightCore
import HostwrightScheduler

public struct SchedulerDecisionWorkloadBinding:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let workloadID: UUID
    public let nodeID: UUID
    public let resources: ResourceVector
    public let capacityDigest: String
    public let capacityGeneration: Int64
    public let nodeMetadataDigest: String?
    public let ownerSubjectID: String
    public let projectUUID: String
    public let runtimeOwnership: SchedulerRuntimeOwnershipBinding?
    public let lifecycleWorkload: SchedulerWorkload?

    public init(
        workloadID: UUID,
        nodeID: UUID,
        resources: ResourceVector,
        capacityDigest: String,
        capacityGeneration: Int64,
        ownerSubjectID: String,
        projectUUID: String,
        runtimeOwnership: SchedulerRuntimeOwnershipBinding? = nil,
        lifecycleWorkload: SchedulerWorkload? = nil,
        nodeMetadataDigest: String? = nil
    ) throws {
        try SchedulerAdmissionValidation.digest(
            capacityDigest,
            field: "decision-binding-capacity-digest"
        )
        try SchedulerAdmissionValidation.generation(
            capacityGeneration,
            field: "decision-binding-capacity-generation"
        )
        if let nodeMetadataDigest {
            try SchedulerAdmissionValidation.digest(nodeMetadataDigest, field: "decision-binding-node-metadata-digest")
        }
        try SchedulerAdmissionValidation.subject(
            ownerSubjectID
        )
        guard HostwrightResourceUUID.isValid(projectUUID) else {
            throw SchedulerAdmissionError.invalidBinding(
                field: "decision-binding-project-uuid"
            )
        }
        if let runtimeOwnership {
            guard runtimeOwnership.projectUUID == projectUUID.lowercased(),
                  runtimeOwnership.matches(workloadID: workloadID) else {
                throw SchedulerAdmissionError.invalidBinding(
                    field: "decision-binding-runtime-ownership"
                )
            }
        }
        if let lifecycleWorkload {
            guard runtimeOwnership?.lifecycleWorkloadID == workloadID,
                  lifecycleWorkload.workloadID == workloadID,
                  try lifecycleWorkload.capacityCharge() == resources,
                  lifecycleWorkload.subjectID == ownerSubjectID,
                  lifecycleWorkload.projectID == projectUUID.lowercased() else {
                throw SchedulerAdmissionError.invalidBinding(field: "decision-binding-lifecycle-workload")
            }
        }
        self.lifecycleWorkload = lifecycleWorkload
        self.workloadID = workloadID
        self.nodeID = nodeID
        self.resources = resources
        self.capacityDigest = capacityDigest
        self.capacityGeneration = capacityGeneration
        self.nodeMetadataDigest = nodeMetadataDigest
        self.ownerSubjectID = ownerSubjectID
        self.projectUUID = projectUUID.lowercased()
        self.runtimeOwnership = runtimeOwnership
    }

    private enum CodingKeys: String, CodingKey {
        case workloadID
        case nodeID
        case resources
        case capacityDigest
        case capacityGeneration
        case ownerSubjectID
        case projectUUID
        case runtimeOwnership
        case lifecycleWorkload
        case nodeMetadataDigest
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            workloadID: values.decode(UUID.self, forKey: .workloadID),
            nodeID: values.decode(UUID.self, forKey: .nodeID),
            resources: values.decode(ResourceVector.self, forKey: .resources),
            capacityDigest: values.decode(String.self, forKey: .capacityDigest),
            capacityGeneration: values.decode(
                Int64.self,
                forKey: .capacityGeneration
            ),
            ownerSubjectID: values.decode(String.self, forKey: .ownerSubjectID),
            projectUUID: values.decode(String.self, forKey: .projectUUID),
            runtimeOwnership: values.decodeIfPresent(
                SchedulerRuntimeOwnershipBinding.self,
                forKey: .runtimeOwnership
            ),
            lifecycleWorkload: values.decodeIfPresent(SchedulerWorkload.self, forKey: .lifecycleWorkload),
            nodeMetadataDigest: values.decodeIfPresent(String.self, forKey: .nodeMetadataDigest)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(workloadID, forKey: .workloadID)
        try values.encode(nodeID, forKey: .nodeID)
        try values.encode(resources, forKey: .resources)
        try values.encode(capacityDigest, forKey: .capacityDigest)
        try values.encode(capacityGeneration, forKey: .capacityGeneration)
        try values.encodeIfPresent(nodeMetadataDigest, forKey: .nodeMetadataDigest)
        try values.encode(ownerSubjectID, forKey: .ownerSubjectID)
        try values.encode(projectUUID, forKey: .projectUUID)
        try values.encodeIfPresent(runtimeOwnership, forKey: .runtimeOwnership)
        try values.encodeIfPresent(lifecycleWorkload, forKey: .lifecycleWorkload)
    }
}
