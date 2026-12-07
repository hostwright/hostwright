import Foundation
import HostwrightCLI
import HostwrightCore
import HostwrightScheduler
@testable import HostwrightState
import XCTest
@testable import HostwrightDaemon

final class DaemonClusterHostPlacementTests: XCTestCase {
    func testWorkerOnlyUpExplainsEveryControlHostRequirementBeforePlanning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-host-placement-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        _ = try MeasuredWorkerLink(controlStore: store)
        let lifecycle = DaemonClusterLifecycleCommand(store: store, links: DaemonClusterControlLinks())
        let text = """
            version: 3
            project: host-placement
            networks:
              guarded: {}
            services:
              bound:
                image: local/bound:latest
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
                volumes:
                  - type: bind
                    source: ./data
                    target: /data
                networks: [guarded]
                hostAccess:
                  - hostname: api.hostwright.internal
                    protocol: tcp
                    addressClass: loopback
                    port: 8080
                secretEnv:
                  FILE: local-file:///var/db/hostwright/fixture-secret
                  ENV: env-file:///var/db/hostwright/fixture.env#VALUE
            """
        do {
            _ = try await lifecycle.run(.init(command: .up, manifestPath: "host-placement.yaml", dryRun: true, cluster: true),
                                        text: text, subject: "placement-fixture")
            XCTFail("The worker preview cannot place a service that requires the control host.")
        } catch let diagnostic as HostwrightDiagnostic {
            XCTAssertEqual(diagnostic.code, .daemonUnavailable)
            XCTAssertTrue(diagnostic.message.contains("Service 'bound'"))
            for feature in SchedulerControlHostFeature.allCases {
                XCTAssertTrue(diagnostic.message.contains(feature.description), diagnostic.message)
            }
        }
        let project = try XCTUnwrap(UUID(uuidString: HostwrightResourceUUID.legacy(kind: "project", identifier: "project-host-placement")))
        XCTAssertNil(try ClusterInitialUpJournal(store: store).load(project: project))
        XCTAssertTrue(try store.operationGroups.loadAll().isEmpty)
    }
}
