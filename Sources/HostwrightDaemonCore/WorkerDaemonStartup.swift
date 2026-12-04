import Foundation
import HostwrightCore
import HostwrightNetworkHelperCore
import HostwrightState

enum WorkerDaemonStartup {
    static func requireCompatibleAuthority(store: SQLiteStateStore, role: DaemonRole) throws {
        switch try ClusterWorkerMutationGuard(store: store).installedAuthority() {
        case .worker where role != .worker:
            throw DaemonError.invalidConfiguration("This state database belongs to an enrolled cluster worker.")
        case .control where role != .control:
            throw DaemonError.invalidConfiguration("This state database belongs to a cluster control Mac.")
        default:
            return
        }
    }

    static func networkHelper(for configuration: DaemonConfiguration) throws -> WorkerNetworkHelper? {
        guard configuration.role == .worker else { return nil }
        guard let resolution = configuration.stateStoreConfiguration.localPathResolution,
              let executable = Bundle.main.executableURL else {
            throw DaemonError.invalidConfiguration("The worker network helper requires an installation runtime directory.")
        }
        return WorkerNetworkHelper(installation: resolution, executable: executable)
    }

    static func requireLocalMutation(store: SQLiteStateStore, projectID: String) throws {
        let identifier = try store.schedulerAdmissions.projectResourceUUID(forProjectID: projectID)
            ?? HostwrightResourceUUID.legacy(kind: "project", identifier: projectID)
        guard let project = UUID(uuidString: identifier) else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "The worker requires an exact project identity.")
        }
        if let protection = try ClusterWorkerMutationGuard(store: store).protection(projectUUID: project) {
            throw HostwrightDiagnostic(code: .daemonDenied, message: protection.message)
        }
    }
}

struct WorkerNetworkHelper: Sendable {
    struct Unavailable: Error {}

    private let client: NetworkHelperClient

    init(installation: HostwrightLocalPathResolution, executable: URL) {
        let runtime = URL(fileURLWithPath: installation.layout.runtimeDirectory, isDirectory: true)
            .appendingPathComponent("network-helper", isDirectory: true)
        client = NetworkHelperClient(configuration: NetworkHelperClientConfiguration(
            executableURL: executable.deletingLastPathComponent().appendingPathComponent("hostwright-network-helper"),
            runtimeDirectoryURL: runtime,
            helperIdleTimeoutMilliseconds: 15_000,
            stateDatabaseURL: URL(fileURLWithPath: installation.stateDatabasePath)
        ))
    }

    func refresh() async throws {
        do {
            try await client.bootstrap()
        } catch {
            throw Unavailable()
        }
    }
}
