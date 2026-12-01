import Foundation
import HostwrightCore
import HostwrightState

public struct ClusterNodeRemoveOptions: Equatable, Sendable {
    let identifier: String
    let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        guard arguments.count == 3 || (arguments.count == 4 && arguments[3] == "--json") else {
            throw CLIUsageError("Use node remove <name|uuid> [--json].")
        }
        return Self(identifier: try CLICommand.validatedNodeIdentifier(arguments[2]),
                    output: arguments.count == 4 ? .json : .text)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        let denied = HostwrightDiagnostic(
            code: .daemonDenied, message: "Worker revocation requires an authenticated, initialized control daemon."
        )
        guard let repository = environment.clusterWorkerRemovals, let revoke = environment.revokeClusterWorker,
              let identity = environment.lifecycleOperationIdempotencyKeySHA256,
              identity.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              let operation = UUID(uuidString: HostwrightResourceUUID.legacy(kind: "cluster-worker-removal", identifier: identity)) else {
            throw denied
        }

        let intent: ClusterWorkerRemovalIntent
        do {
            guard let authority = try repository.controlAuthority() else { throw denied }
            guard let node = try repository.workerUUID(nameOrUUID: identifier) else {
                throw HostwrightDiagnostic(code: .daemonDenied, message: "The selected node is not an enrolled worker.")
            }
            intent = try hostwrightWaitForAsync { try await revoke(node, authority, operation) }
        } catch is CancellationError {
            throw CancellationError()
        } catch let diagnostic as HostwrightDiagnostic {
            throw diagnostic
        } catch ClusterWorkerRemovalError.controlUnavailable, ClusterWorkerRemovalError.staleAuthority {
            throw denied
        } catch ClusterWorkerRemovalError.workerNotFound {
            throw HostwrightDiagnostic(code: .confirmationMismatch, message: "The authorized worker changed before revocation.")
        } catch ClusterWorkerRemovalError.operationConflict {
            throw HostwrightDiagnostic(code: .confirmationMismatch, message: "This removal request already identifies a different worker.")
        } catch {
            throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: "The daemon could not commit the worker revocation.")
        }

        let result = Output(
            nodeUUID: intent.workerUUID.uuidString.lowercased(), clusterOperationUUID: intent.id.uuidString.lowercased(),
            membershipEpoch: intent.revokedEpoch, revokedAtMilliseconds: intent.revokedAtMilliseconds
        )
        if output == .json { return CLIRunResult(standardOutput: CLIJSON.codable(result)) }
        return CLIRunResult(standardOutput: "Revoked worker \(result.nodeUUID) at membership epoch \(result.membershipEpoch).\n")
    }

    private struct Output: Encodable {
        let kind = "node.remove"
        let condition = "Revoked"
        let nodeUUID: String
        let clusterOperationUUID: String
        let membershipEpoch: Int64
        let revokedAtMilliseconds: Int64
    }
}
