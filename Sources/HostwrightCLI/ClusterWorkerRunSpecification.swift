import Foundation
import HostwrightCluster
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

enum ClusterWorkerRunSpecification {
    static func service(
        identity: RuntimeServiceIdentity, projectUUID: String, assignment: ClusterAcceptedAssignment, image: RuntimeImageDigestLock,
        store: SQLiteStateStore
    ) throws -> DesiredRuntimeService {
        let (manifest, template) = try template(identity: identity, projectUUID: projectUUID, assignment: assignment)
        guard image.requestedReference == template.image, image.operatingSystem == template.platformOperatingSystem,
              image.architecture == template.platformArchitecture else { throw ClusterAssignmentStateError.invalidBinding }
        if manifest.imageTrust != nil {
            let mapping = try ImageTrustPolicyMapping.map(manifest)
            if assignment.nodeUUID == assignment.controlNodeUUID {
                guard try ClusterWorkerImagePullRequest.pinnedDigest(for: template.image) == image.descriptorDigest else {
                    throw ClusterDelegatedImageTrustError.bindingMismatch
                }
                let active = lifecycleImageTrustAuthorities(mapping.policy, at: Date())
                let records = try store.imageTrust.loadVerifications(projectID: "project-\(identity.projectName)",
                    serviceName: identity.serviceName, descriptorDigest: image.descriptorDigest)
                guard try records.contains(where: { record in
                    guard record.exceptionID == nil else { return false }
                    return try lifecycleVerifiedImageEvidence(record, policy: mapping.policy, material: mapping.material,
                        activeAuthorityIDs: active, store: store)
                }) else { throw ClusterDelegatedImageTrustError.insufficientEvidence }
            } else {
                let scope = try ClusterWorkerImageTrustScope(assignment: assignment, expectedPolicySHA256: mapping.material.policySHA256)
                try ClusterDelegatedImageTrustRepository(store: store).requireVerified(
                    scope: scope, service: identity.serviceName, descriptorDigest: image.descriptorDigest
                )
            }
        }
        return LifecycleImageLockBinder.withLock(template, lock: image, identity: identity, dependencies: [])
    }

    static func template(
        identity: RuntimeServiceIdentity, projectUUID: String, assignment: ClusterAcceptedAssignment
    ) throws -> (HostwrightManifest, DesiredRuntimeService) {
        try template(identity: identity, projectUUID: projectUUID,
                     manifest: ManifestValidator.validated(assignment.inputs.canonicalManifest))
    }

    static func template(
        identity: RuntimeServiceIdentity, projectUUID: String, manifest: HostwrightManifest
    ) throws -> (HostwrightManifest, DesiredRuntimeService) {
        guard manifest.project == identity.projectName,
              let declared = manifest.services.first(where: { $0.name == identity.serviceName }),
              declared.secretEnv.isEmpty else { throw ClusterAssignmentStateError.invalidBinding }
        let mapped = ManifestRuntimeMapper.map(manifest, projectResourceUUID: projectUUID, schedulerAdmissionValidated: true)
        guard let template = mapped.desiredState.services.first(where: {
            $0.logicalServiceName == declared.name && $0.replicaIndex == 0
        }) else { throw ClusterAssignmentStateError.invalidBinding }
        return (manifest, template)
    }
}
