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
    func verifyRestart(
        project: UUID, manifest: String, path: String, subject: String, actor: LocalSubject, store: SQLiteStateStore,
        links: DaemonClusterControlLinks, environment: CLIEnvironment,
        control: HostwrightTestRuntimeCommand.Node, worker: HostwrightTestRuntimeCommand.Node
    ) async throws {
        func controller() -> DaemonClusterLifecycleCommand {
            let reopened = SQLiteStateStore(configuration: store.configuration)
            let auth = DaemonClusterInitialUpAuthorization(store: reopened, rbac: .init(repository: reopened.rbac),
                admission: .init(repository: reopened.admission))
            return DaemonClusterLifecycleCommand(store: reopened, links: links, authorization: auth, controlEnvironment: { _ in environment })
        }
        func invoke(_ daemon: DaemonClusterLifecycleCommand, _ verb: String = "restart", confirmation: String? = nil) throws -> CLIRunResult {
            let args = [verb, path, "--cluster", "--timeout", "30", "--parallelism", "1", "--json"]
                + (confirmation.map { ["--confirm-plan", $0] } ?? ["--dry-run"])
            let route = try CLIControlRoute.classify(arguments: args)
                .withAuthorizationScope(.init(projectIdentifier: project.uuidString.lowercased(), resourceIdentifier: nil))
            XCTAssertEqual(route.mutating, confirmation != nil)
            let caller = ClusterLifecycleCaller(request: .init(requestID: UUID().uuidString.lowercased(), operation: route.operation,
                timeoutMilliseconds: 30_000, body: route.requestBody()), actor: actor)
            var client = environment.authorizingClusterLifecycle(as: subject, caller: caller)
            client.readBoundedTextFile = { requested, limit in try XCTUnwrap(requested == path && manifest.utf8.count <= limit ? manifest : nil) }
            client.runClusterLifecycle = { options, text, subject, caller in try await daemon.run(options, text: text, subject: subject, caller: caller) }
            return HostwrightCLI.run(arguments: args, environment: client)
        }
        struct Report: Decodable {
            let clusterPlanSHA256: String
            let phase: String
            let stopOperationUUID: UUID
            let startOperationUUID: UUID
        }
        func report(_ result: CLIRunResult) throws -> Report {
            try JSONDecoder().decode(Report.self, from: Data(result.standardOutput.utf8))
        }
        let initial = controller()
        let draft = try invoke(initial)
        guard draft.exitCode == 0 else { XCTFail(draft.standardError); return }
        let approval = try report(draft)
        XCTAssertEqual(approval.phase, "planned")
        XCTAssertEqual(try invoke(initial, confirmation: String(repeating: "f", count: 64)).exitCode, CLIExitCode.confirmationMismatch.rawValue)
        let first = try invoke(initial, confirmation: approval.clusterPlanSHA256)
        XCTAssertEqual(first.exitCode, CLIExitCode.partialFailure.rawValue, first.standardError)
        XCTAssertEqual(try report(first).phase, "stopping")
        XCTAssertNotEqual(try invoke(controller(), "stop").exitCode, 0)
        let second = try invoke(controller(), confirmation: approval.clusterPlanSHA256)
        XCTAssertEqual(second.exitCode, CLIExitCode.partialFailure.rawValue, second.standardError)
        XCTAssertEqual(try report(second).phase, "starting")
        XCTAssertNotEqual(try invoke(controller(), "start").exitCode, 0)
        let completed = try invoke(controller(), confirmation: approval.clusterPlanSHA256)
        XCTAssertEqual(completed.exitCode, 0, completed.standardError)
        let finished = try report(completed)
        XCTAssertEqual(finished.phase, "completed")
        XCTAssertEqual(finished.stopOperationUUID, approval.stopOperationUUID)
        XCTAssertEqual(finished.startOperationUUID, approval.startOperationUUID)
        XCTAssertEqual(try invoke(controller(), confirmation: approval.clusterPlanSHA256).exitCode, 0)
        let local = try await control.runtime.recordedActions().map(\.kind)
        let remote = try await worker.runtime.recordedActions().map(\.kind)
        XCTAssertEqual(local, ["create", "start", "stop", "start"])
        XCTAssertEqual(remote, ["create", "start", "stop", "start"])
    }
}
#endif
