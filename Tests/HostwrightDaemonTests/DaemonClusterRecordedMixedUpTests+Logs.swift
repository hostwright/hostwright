#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightPolicy
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

extension DaemonClusterRecordedMixedUpTests {
    func replicaLogs(
        store: SQLiteStateStore, project: UUID, links: DaemonClusterControlLinks, actor: LocalSubject,
        controlEnvironment: CLIEnvironment, audit: any ControlSecurityAuditRecording
    ) throws -> CLIRunResult {
        let auth = DaemonClusterInitialUpAuthorization(store: store, rbac: .init(repository: store.rbac),
            admission: .init(repository: store.admission))
        let service = DaemonClusterReplicaLogs(store: store, links: links, authorization: auth, audit: audit)
        let arguments = ["logs", "web", "--cluster", "--project", project.uuidString, "--replica", "0", "--tail", "1", "--json"]
        guard case .clusterReplicaLogs(let options) = try CLICommand.parse(arguments: arguments) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(service.scope(options))
        let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
            operation: route.operation, timeoutMilliseconds: 10_000, body: route.requestBody())
        var environment = controlEnvironment.authorizingClusterLifecycle(as: actor.identifier, caller: .init(request: request, actor: actor))
        environment.clusterReplicaLogScope = { try service.scope($0) }
        environment.readClusterReplicaLogs = { try await service.read($0, caller: $1) }
        let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
        return try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
    }

    func requireWorkerLog(_ result: CLIRunResult, node: UUID, operation: UUID) throws {
        struct Logs: Decodable {
            let nodeUUID: UUID
            let operationUUID: UUID
            let lineLimit: Int
            let text: String
        }
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        let page = try JSONDecoder().decode(Logs.self, from: Data(result.standardOutput.utf8))
        XCTAssertEqual(page.nodeUUID, node)
        XCTAssertEqual(page.operationUUID, operation)
        XCTAssertEqual(page.lineLimit, 1)
        XCTAssertEqual(page.text.trimmingCharacters(in: .newlines), "Recorded start web")
    }
}
#endif
