#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightCore
import HostwrightPolicy
@testable import HostwrightDaemon
@testable import HostwrightState
import XCTest

extension DaemonClusterRecordedMixedUpTests {
    struct WorkerPage: Decodable {
        struct Replica: Decodable {
            let nodeUUID: UUID
            let observationStatus: String
            let observation: ClusterReplicaObservation.Native?
        }
        let operationUUID: UUID
        let operationKind: String
        let replicas: [Replica]
    }
    func status(
        store: SQLiteStateStore, project: UUID, links: DaemonClusterControlLinks,
        actor: LocalSubject, controlEnvironment: CLIEnvironment
    ) throws -> WorkerPage {
        let handler = DaemonClusterProjectStatus(store: store, links: links)
        let auth = DaemonClusterInitialUpAuthorization(store: store, rbac: RBACAuthorizationEngine(repository: store.rbac),
            admission: AdmissionPolicyEngine(repository: store.admission))
        let arguments = ["status", "--cluster", "--project", project.uuidString, "--json"]
        let route = try CLIControlRoute.classify(arguments: arguments)
        let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
            operation: route.operation, timeoutMilliseconds: 10_000, body: route.requestBody())
        var environment = controlEnvironment.authorizingClusterLifecycle(as: actor.identifier, caller: .init(request: request, actor: actor))
        environment.clusterProjectStatus = { options, caller in
            try await handler.run(options, subject: caller.actor.identifier,
                                  authorize: auth.projectStatusFence(options, caller: caller))
        }
        let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
        let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        return try JSONDecoder().decode(WorkerPage.self, from: Data(result.standardOutput.utf8))
    }
}
#endif
