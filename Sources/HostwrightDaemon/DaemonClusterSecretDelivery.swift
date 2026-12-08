import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightSecrets
import HostwrightState

struct DaemonClusterSecretDelivery: Sendable {
    struct Target: Sendable {
        struct BindingKey: Hashable, Sendable {
            let workload: UUID
            let service: String
            let name: String

            init(workload: UUID, service: String, name: String) {
                self.workload = workload
                self.service = service
                self.name = name
            }

            init(_ scope: ClusterSecretBindingScope) {
                self.init(workload: scope.workloadUUID, service: scope.serviceName, name: scope.name)
            }
        }

        let project: UUID
        let projectName: String
        let node: UUID
        let references: [BindingKey: HostwrightSecretReference]
    }

    let store: SQLiteStateStore
    let resolver: @Sendable () -> any HostwrightSecretResolving

    static func target(for request: ClusterWorkerPlanSliceRequest) throws -> Target? {
        guard request.command == .up, let offer = request.offer else { return nil }
        let manifest = try ManifestValidator.validated(offer.inputs.canonicalManifest)
        guard let projectName = manifest.project else { throw ClusterSecretBindingError.invalidScope }
        let services = Dictionary(uniqueKeysWithValues: manifest.services.filter { !$0.secretEnv.isEmpty }.map {
            ($0.name, $0.secretEnv)
        })
        guard !services.isEmpty else { return nil }
        let placements = try JSONDecoder().decode(ClusterPlacementMap.self, from: Data(offer.inputs.canonicalPlacementMapJSON.utf8))
        guard placements.projectUUID == offer.projectUUID else { throw ClusterSecretBindingError.bindingMismatch }
        var references: [Target.BindingKey: HostwrightSecretReference] = [:]
        for replica in placements.replicas where replica.nodeUUID == request.targetNodeUUID {
            guard let names = services[replica.serviceName] else { continue }
            guard let workload = UUID(uuidString: replica.placementID(projectUUID: placements.projectUUID)) else {
                throw ClusterSecretBindingError.invalidScope
            }
            for (name, reference) in names {
                let key = Target.BindingKey(workload: workload, service: replica.serviceName, name: name)
                guard reference.providerKind != .localFile, reference.providerKind != .environmentFile,
                      references.updateValue(reference, forKey: key) == nil else { throw ClusterSecretBindingError.bindingMismatch }
            }
        }
        guard !references.isEmpty else { return nil }
        return Target(project: offer.projectUUID, projectName: projectName, node: request.targetNodeUUID, references: references)
    }

    func requirePolicy(_ target: Target) throws {
        guard try ClusterSecretPolicyRepository(store: store).allowsInitialPlacement(
            target.node, projectUUID: target.project, projectName: target.projectName
        ) else { throw ClusterSecretBindingError.bindingMismatch }
    }

    func deliver(
        _ target: Target, slice: ClusterWorkerPlanSliceRequest, binding: ClusterAssignmentBinding,
        on session: ClusterEnrolledHeartbeat.ControlSession, recorder: (any ControlSecurityAuditRecording)?, subject: String?,
        authorize: @escaping @Sendable () throws -> Void,
        acknowledge: (ClusterSecretBindingScope) throws -> Void
    ) async throws {
        let staged = try await session.stageSecrets(slice, confirmation: binding.nodePlanSHA256, timeout: .seconds(30),
            recorder: recorder, subject: subject, authorize: authorize)
        guard staged.bindings.count == target.references.count,
              Set(staged.bindings.map(Target.BindingKey.init)) == Set(target.references.keys) else {
            throw ClusterSecretBindingError.bindingMismatch
        }
        for scope in staged.bindings {
            try authorize()
            guard let reference = target.references[Target.BindingKey(scope)] else { throw ClusterSecretBindingError.bindingMismatch }
            let workload = try HostwrightSecretWorkloadScope(
                projectID: scope.projectUUID, resourceID: scope.workloadUUID, generation: scope.generation, serviceName: scope.serviceName
            )
            let value = try HostwrightSecretValue(resolver().resolve(
                reference: reference, for: workload, environmentKey: scope.name, at: Date()
            ).stringValue())
            try authorize()
            try await session.installSecret(
                value, request: .init(operationUUID: slice.operationUUID, binding: binding, scope: scope),
                timeout: .seconds(30), recorder: recorder, subject: subject, authorize: authorize
            )
            try acknowledge(scope)
        }
    }
}
