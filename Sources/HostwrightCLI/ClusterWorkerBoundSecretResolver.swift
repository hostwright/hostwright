import Foundation
import HostwrightCluster
import HostwrightManifest
import HostwrightReconciler
import HostwrightSecrets
import HostwrightState

struct ClusterWorkerBoundSecretResolver: HostwrightSecretResolving {
    private let assignment: ClusterAcceptedAssignment
    private let repository: ClusterSecretBindingRepository
    private let storage: ClusterWorkerSecretInstallation.Storage
    private let references: [UUID: HostwrightSecretReference]
    private let requireCurrent: @Sendable () throws -> Void

    init(
        plan: LifecyclePlan, assignment: ClusterAcceptedAssignment, store: SQLiteStateStore,
        storage: ClusterWorkerSecretInstallation.Storage, requireCurrent: @escaping @Sendable () throws -> Void
    ) throws {
        self.assignment = assignment
        repository = ClusterSecretBindingRepository(store: store)
        self.storage = storage
        self.requireCurrent = requireCurrent
        let scopes = try ClusterWorkerSecretStaging.bindings(plan: plan, assignment: assignment.binding, inputs: assignment.inputs)
        guard !scopes.isEmpty else { throw ClusterSecretBindingError.missing }
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        let services = Dictionary(uniqueKeysWithValues: manifest.services.map { ($0.name, $0.secretEnv) })
        var references: [UUID: HostwrightSecretReference] = [:]
        for scope in scopes {
            try requireCurrent()
            guard let reference = services[scope.serviceName]?[scope.name],
                  try repository.phase(scope, for: assignment) == .installed else { throw ClusterSecretBindingError.missing }
            guard references.updateValue(reference, forKey: scope.bindingUUID) == nil else { throw ClusterSecretBindingError.bindingMismatch }
        }
        self.references = references
    }

    func resolve(
        reference: HostwrightSecretReference, for workload: HostwrightSecretWorkloadScope,
        environmentKey: String, at resolutionTime: Date
    ) throws -> HostwrightSecretResolution {
        let scope = try ClusterSecretBindingScope(
            assignmentUUID: assignment.binding.assignmentUUID, projectUUID: workload.projectID, nodeUUID: assignment.nodeUUID,
            workloadUUID: workload.resourceID, generation: workload.generation, serviceName: workload.serviceName, name: environmentKey
        )
        try requireCurrent()
        guard references[scope.bindingUUID] == reference,
              try repository.phase(scope, for: assignment) == .installed else { throw ClusterSecretBindingError.missing }
        let value = try storage.read(ClusterWorkerSecretItem.reference(scope.bindingUUID), scope.bindingUUID)
        try requireCurrent()
        return HostwrightSecretResolution(
            value: value, metadata: try HostwrightSecretResolutionMetadata(
                providerID: "cluster-worker-keychain", providerKind: .keychain, version: scope.bindingUUID.uuidString,
                observedAt: resolutionTime
            )
        )
    }
}
