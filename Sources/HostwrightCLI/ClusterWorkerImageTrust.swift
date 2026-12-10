import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package enum ClusterWorkerImageTrust {
    package static func delegate(
        manifest: HostwrightManifest, servicesByNode: [UUID: Set<String>], offers: [UUID: ClusterAssignmentOffer],
        control: UUID, operation: UUID, store: SQLiteStateStore, now: Date = Date()
    ) throws -> [UUID: ClusterDelegatedImageTrustBundle] {
        let mapping = try ImageTrustPolicyMapping.map(manifest)
        guard let project = manifest.project, Set(servicesByNode.keys) == Set(offers.keys) else {
            throw ClusterDelegatedImageTrustError.bindingMismatch
        }
        let active = lifecycleImageTrustAuthorities(mapping.policy, at: now)
        let assignedServices = Set(servicesByNode.values.flatMap { $0 })
        let verified = try Dictionary(uniqueKeysWithValues: manifest.services.filter { assignedServices.contains($0.name) }.map { service in
            let descriptor = try pinnedDigest(service)
            let candidates = try store.imageTrust.loadVerifications(
                projectID: "project-\(project)", serviceName: service.name, descriptorDigest: descriptor
            )
            guard let record = try candidates.reversed().first(where: { record in
                guard record.exceptionID == nil else { return false }
                return try lifecycleVerifiedImageEvidence(
                    record, policy: mapping.policy, material: mapping.material, activeAuthorityIDs: active, store: store
                )
            }) else {
                let workers = servicesByNode.filter { $0.value.contains(service.name) }.keys
                    .map { $0.uuidString.lowercased() }.sorted().joined(separator: ",")
                throw HostwrightDiagnostic(code: .imageDenied,
                    message: "No current image trust for project project-\(project), service \(service.name), digest \(descriptor), "
                        + "policy \(mapping.material.policySHA256), workers \(workers).")
            }
            return (service.name, record)
        })
        return try Dictionary(uniqueKeysWithValues: offers.map { node, offer in
            let records = try servicesByNode[node, default: []].sorted().map { service in
                guard let record = verified[service] else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
                return ClusterDelegatedImageTrust(
                    offer: offer, nodeUUID: node, controlNodeUUID: control, clusterOperationUUID: operation,
                    verification: record, material: mapping.material
                )
            }
            let bundle = ClusterDelegatedImageTrustBundle(policySHA256: mapping.material.policySHA256, records: records)
            try bundle.validate()
            return (node, bundle)
        })
    }

    static func validateOffer(
        _ bundle: ClusterDelegatedImageTrustBundle?, offer: ClusterAssignmentOffer,
        input: ClusterAssignmentPlanningInput, placement: ClusterPlacementSlice, plan: LifecyclePlan, now: Date = Date()
    ) throws {
        let manifest = try ManifestValidator.validated(input.inputs.canonicalManifest)
        guard manifest.imageTrust != nil, plan.command == .up || plan.command == .start else {
            guard bundle == nil else { throw ClusterDelegatedImageTrustError.bindingMismatch }
            return
        }
        guard let bundle else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
        try bundle.validate()
        let scope = try ClusterWorkerImageTrustScope(assignment: ClusterAcceptedAssignment(
            binding: offer.confirmed(nodePlanSHA256: plan.planSHA256), inputs: input.inputs, nodeUUID: input.nodeUUID,
            controlNodeUUID: input.controlNodeUUID, clusterOperationUUID: input.operationUUID
        ), expectedPolicySHA256: bundle.policySHA256)
        let names = Set(placement.replicas.map(\.serviceName))
        let services = Dictionary(uniqueKeysWithValues: manifest.services.filter { names.contains($0.name) }.map { ($0.name, $0) })
        guard Set(bundle.records.map(\.verification.serviceName)) == names else {
            throw ClusterDelegatedImageTrustError.insufficientEvidence
        }
        for record in bundle.records {
            let serviceName = record.verification.serviceName
            guard let service = services[serviceName] else { throw ClusterDelegatedImageTrustError.bindingMismatch }
            try scope.require(record, service: serviceName, digest: pinnedDigest(service), now: now)
        }
    }

    static func requirePlanLocks(_ plan: LifecyclePlan) throws {
        guard let scope = plan.clusterScope, scope.imageTrustPolicySHA256 != nil else { return }
        for node in plan.nodes where node.action == .create {
            let service = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(node.desiredSpecificationJSONRedacted)
            guard let imageLock = service.imageLock,
                  try ClusterWorkerImagePullRequest.pinnedDigest(for: service.image) == imageLock.descriptorDigest else {
                throw ClusterDelegatedImageTrustError.insufficientEvidence
            }
            _ = try imageLock.bound(to: scope.nodeUUID)
        }
    }

    static func requireCurrent(
        services: [HostwrightService], assignment: ClusterAcceptedAssignment, plan: LifecyclePlan, store: SQLiteStateStore
    ) throws {
        guard let scope = plan.clusterScope, let policy = scope.imageTrustPolicySHA256,
              assignment.binding.nodePlanSHA256 == plan.planSHA256, assignment.binding.fencingToken == scope.fencingToken,
              assignment.nodeUUID == scope.nodeUUID, assignment.clusterOperationUUID == scope.operationUUID else {
            throw ClusterDelegatedImageTrustError.bindingMismatch
        }
        let trusted = try ClusterWorkerImageTrustScope(assignment: assignment, expectedPolicySHA256: policy)
        let repository = ClusterDelegatedImageTrustRepository(store: store)
        for service in services {
            try repository.requireVerified(scope: trusted, service: service.name, descriptorDigest: pinnedDigest(service))
        }
    }

    private static func pinnedDigest(_ service: HostwrightService) throws -> String {
        guard let reference = service.image else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
        return try ClusterWorkerImagePullRequest.pinnedDigest(for: reference)
    }
}
