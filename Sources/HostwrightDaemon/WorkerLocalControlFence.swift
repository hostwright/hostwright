import Foundation
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightControlTransport
import HostwrightState

struct WorkerLocalControlFence: Sendable {
    let guardStore: ClusterWorkerMutationGuard

    private static let projectOperations: Set<String> = [
        "apply", "cleanup", "up", "down", "run", "start", "stop", "restart", "rm", "update",
        "volume", "exec", "attach", "cp"
    ]

    init(store: SQLiteStateStore) {
        guardStore = ClusterWorkerMutationGuard(store: store)
    }

    func refusal(request: ControlRequestEnvelope, route: CLIControlRoute?) throws -> ControlResponseEnvelope? {
        let projectOperation = Self.projectOperations.contains(request.operation)
            || SchedulerControlOperations.mutatingOperations.contains(request.operation)
        let interactive = route?.execution == .stream(.exec) || route?.execution == .stream(.attach)
        guard (route?.mutating ?? projectOperation) || interactive else { return nil }

        if let project = route?.authorizationScope.projectIdentifier.flatMap(UUID.init(uuidString:)) {
            guard let protected = try guardStore.protection(projectUUID: project) else { return nil }
            return response(request, code: "workerClusterOwned", message: protected.message)
        }
        guard projectOperation || interactive else { return nil }
        return response(
            request, code: "workerProjectScopeRequired",
            message: "Use the authenticated CLI route with an exact project for worker mutations."
        )
    }

    func requireMutableTarget(_ request: ControlStreamOpenRequest) throws {
        guard request.source == .exec || request.source == .attach else { return }
        guard let uuid = request.target.flatMap(UUID.init(uuidString:)) else {
            throw ControlStreamAuthorizationError.invalidRequest
        }
        if try guardStore.protection(resourceUUID: uuid) != nil {
            throw ControlStreamAuthorizationError.admissionDenied
        }
    }

    private func response(_ request: ControlRequestEnvelope, code: String, message: String) -> ControlResponseEnvelope {
        ControlResponseEnvelope(
            requestID: request.requestID, status: .error, reasonCode: .unauthorized,
            error: SanitizedError(code: code, message: message)
        )
    }
}
