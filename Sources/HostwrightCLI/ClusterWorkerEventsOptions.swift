import Foundation
import HostwrightCore
import HostwrightState

public struct ClusterWorkerEventsOptions: Equatable, Sendable {
    package static let operation = "cluster.events.worker"
    package let node: UUID
    package let cursor: String?
    package let limit: Int
    let output: CLIOutputFormat

    static func parse(_ arguments: ArraySlice<String>) throws -> Self {
        let usage = CLIUsageError("Use hostwright cluster events --node <uuid> [--cursor <token>] [--limit <count>] [--json].")
        var node: UUID?
        var cursor: String?
        var limit: Int?
        var output: CLIOutputFormat?
        var flags = arguments.makeIterator()
        while let flag = flags.next() {
            switch flag {
            case "--node" where node == nil:
                guard let value = flags.next(), let selected = UUID(uuidString: value) else { throw usage }
                node = selected
            case "--cursor" where cursor == nil:
                guard let value = flags.next(), (try? HostwrightEventCursor(token: value)) != nil else { throw usage }
                cursor = value
            case "--limit" where limit == nil:
                guard let value = flags.next(), let count = Int(value), (1...ClusterRemoteEventPage.maximumEvents).contains(count)
                else { throw usage }
                limit = count
            case "--json" where output == nil:
                output = .json
            case "--output" where output == nil:
                guard let value = flags.next(), let selected = CLIOutputFormat(rawValue: value) else { throw usage }
                output = selected
            default:
                throw usage
            }
        }
        guard let node else { throw usage }
        return Self(node: node, cursor: cursor, limit: limit ?? ClusterRemoteEventPage.maximumEvents, output: output ?? .text)
    }

    func run(environment: CLIEnvironment) throws -> CLIRunResult {
        guard let read = environment.clusterWorkerEvents, let caller = environment.clusterLifecycleCaller else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Worker events require authenticated access to the control daemon.")
        }
        let page = try read(self, caller)
        return EventsCommandRunner.renderStream(page, pageSize: limit, filters: EventFilters(limit: limit),
            stream: EventStreamCLIOptions(cursor: cursor, clusterOnly: true), output: output, workerNode: node)
    }
}
