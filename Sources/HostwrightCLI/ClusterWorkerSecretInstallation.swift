import Foundation
import HostwrightCluster
import HostwrightCore
import HostwrightReconciler
import HostwrightSecrets
import HostwrightState

package struct ClusterWorkerSecretInstallation: Sendable {
    package struct Storage: Sendable {
        let read: @Sendable (HostwrightSecretReference, UUID) throws -> HostwrightSecretValue
        let create: @Sendable (HostwrightSecretReference, HostwrightSecretValue, UUID) throws -> Void
        let delete: @Sendable (HostwrightSecretReference, UUID) throws -> Void

        package init(_ keychain: MacOSKeychainSecretStore) {
            read = { try keychain.readManagedValue(reference: $0, expectedItemID: $1) }
            create = { _ = try keychain.create(reference: $0, value: $1, itemID: $2) }
            delete = { try keychain.delete(reference: $0, expectedItemID: $1) }
        }

        package init(
            read: @escaping @Sendable (HostwrightSecretReference, UUID) throws -> HostwrightSecretValue,
            create: @escaping @Sendable (HostwrightSecretReference, HostwrightSecretValue, UUID) throws -> Void,
            delete: @escaping @Sendable (HostwrightSecretReference, UUID) throws -> Void
        ) {
            self.read = read
            self.create = create
            self.delete = delete
        }

        func remove(_ bindingUUID: UUID) throws {
            do {
                try delete(ClusterWorkerSecretItem.reference(bindingUUID), bindingUUID)
            } catch SecretStoreError.notFound {
                return
            }
        }
    }

    private let store: SQLiteStateStore
    private let storage: Storage

    package init(store: SQLiteStateStore, storage: Storage) {
        self.store = store
        self.storage = storage
    }

    package func authorize(
        _ request: ClusterWorkerSecretInstallRequest, authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> (@Sendable (HostwrightSecretValue) async throws -> Void) {
        try await ClusterWorkerAssignmentJournal(store: store).withCurrent(
            request.binding, operationUUID: request.operationUUID, authority: authority
        ) { assignment in
            try requireLiveSession()
            try authority.sessionMode.require(.secret)
            try requireStaged(request, assignment: assignment, authority: authority)
            let phase = try ClusterSecretBindingRepository(store: store).phase(request.scope, for: assignment)
            guard phase != .revoking, phase != .revoked else { throw ClusterSecretBindingError.revoked }
            try requireLiveSession()
        }
        return { value in
            try await install(value, request: request, authority: authority, requireLiveSession: requireLiveSession)
        }
    }

    private func requireStaged(
        _ request: ClusterWorkerSecretInstallRequest, assignment: ClusterAcceptedAssignment, authority: ClusterWorkerAssignmentAuthority
    ) throws {
        let scope = request.scope
        guard scope.nodeUUID == authority.nodeUUID,
              let saved = try store.operationGroups.latest(groupIdempotencyKey: request.binding.nodePlanSHA256),
              saved.operationID == request.operationUUID.uuidString.lowercased(), saved.planHash == request.binding.nodePlanSHA256,
              saved.groupKind == "lifecycle-v1", saved.status != .failed, saved.fencingToken == request.binding.fencingToken.uuidString.lowercased() else {
            throw ClusterSecretBindingError.bindingMismatch
        }
        let plan = try LifecyclePersistedIntentCodec.decode(saved.intentJSONRedacted)
        guard plan.command == .up, plan.planSHA256 == request.binding.nodePlanSHA256, plan.clusterScope?.nodeUUID == authority.nodeUUID,
              plan.clusterScope?.operationUUID == request.operationUUID, plan.clusterScope?.fencingToken == request.binding.fencingToken,
              plan.clusterScope?.assignmentGeneration == request.binding.generation, plan.manifestSHA256 == request.binding.manifestSHA256,
              plan.clusterScope?.placementMapSHA256 == request.binding.placementMapSHA256,
              try ClusterWorkerSecretStaging.bindings(plan: plan, assignment: request.binding, inputs: assignment.inputs).contains(scope) else {
            throw ClusterSecretBindingError.bindingMismatch
        }
    }

    package func install(
        _ value: HostwrightSecretValue, request: ClusterWorkerSecretInstallRequest,
        authority: ClusterWorkerAssignmentAuthority, requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws {
        try await ClusterWorkerAssignmentJournal(store: store).withCurrent(
            request.binding, operationUUID: request.operationUUID, authority: authority
        ) { assignment in
            let scope = request.scope
            func requireCurrent() throws {
                try Task.checkCancellation()
                try requireLiveSession()
                try authority.requireCurrent(store: store)
            }
            try requireCurrent()
            try requireStaged(request, assignment: assignment, authority: authority)
            let repository = ClusterSecretBindingRepository(store: store)
            let phase = try repository.reserve(scope, for: assignment, authority: authority, requireLiveSession: requireLiveSession)
            let reference = try ClusterWorkerSecretItem.reference(scope.bindingUUID)
            try requireCurrent()
            do {
                let stored = try storage.read(reference, scope.bindingUUID)
                guard stored.utf8Data == value.utf8Data else { throw ClusterSecretBindingError.valueConflict }
            } catch SecretStoreError.notFound where phase == .reserved {
                try requireCurrent()
                try storage.create(reference, value, scope.bindingUUID)
            }
            try repository.markInstalled(scope, for: assignment, authority: authority, requireLiveSession: requireLiveSession)
            try requireCurrent()
        }
    }
}
