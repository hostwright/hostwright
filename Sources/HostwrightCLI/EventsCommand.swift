import Dispatch
import Foundation
import HostwrightCore
import HostwrightRuntime
import HostwrightState

public enum EventSortOrder: String, Equatable, Sendable {
    case ascending = "asc"
    case descending = "desc"
}

public struct EventFilters: Equatable, Sendable {
    public let type: String?
    public let serviceName: String?
    public let severity: StateEventSeverity?
    public let limit: Int?
    public let sort: EventSortOrder

    public init(type: String? = nil, serviceName: String? = nil, severity: StateEventSeverity? = nil, limit: Int? = nil, sort: EventSortOrder = .ascending) {
        self.type = type
        self.serviceName = serviceName
        self.severity = severity
        self.limit = limit
        self.sort = sort
    }
}

public struct EventStreamCLIOptions: Equatable, Sendable {
    public static let defaultTimeoutSeconds = 30
    public static let maximumTimeoutSeconds = 300

    public let cursor: String?
    public let watch: Bool
    public let timeoutSeconds: Int
    public let clusterOnly: Bool
    package let workerNodeUUID: UUID?

    public init(
        cursor: String? = nil,
        watch: Bool = false,
        timeoutSeconds: Int = EventStreamCLIOptions.defaultTimeoutSeconds,
        clusterOnly: Bool = false,
        workerNodeUUID: UUID? = nil
    ) {
        self.cursor = cursor
        self.watch = watch
        self.timeoutSeconds = timeoutSeconds
        self.clusterOnly = clusterOnly
        self.workerNodeUUID = workerNodeUUID
    }
}

struct EventsCommandRunner {
    static let helpText = """
      hostwright events [--state-db <path>] [--project <name>] [--type <event>] [--service <name>] [--severity info|warning|error] [--limit <1...1000>] [--sort asc|desc] [--cursor beginning|<token>] [--watch] [--timeout <1...300>] [--output text|json]
      hostwright cluster events [--state-db <path>] [--type <event>] [--limit <1...1000>] [--cursor beginning|<token>] [--output text|json]
      hostwright cluster events --node <worker-uuid> [--limit <1...64>] [--cursor beginning|<token>] [--output text|json]
    """

    private static let pollingIntervalSeconds: TimeInterval = 0.1

    let stateStoreConfiguration: StateStoreConfiguration
    let projectName: String?
    let filters: EventFilters
    let stream: EventStreamCLIOptions
    let output: CLIOutputFormat
    let monotonicNow: () -> UInt64
    let sleep: (TimeInterval) -> Void
    let isCancelled: () -> Bool

    init(
        stateStoreConfiguration: StateStoreConfiguration,
        projectName: String?,
        filters: EventFilters,
        stream: EventStreamCLIOptions = EventStreamCLIOptions(),
        output: CLIOutputFormat,
        monotonicNow: @escaping () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        },
        sleep: @escaping (TimeInterval) -> Void = { interval in
            Thread.sleep(forTimeInterval: interval)
        },
        isCancelled: @escaping () -> Bool = { false }
    ) {
        self.stateStoreConfiguration = stateStoreConfiguration
        self.projectName = projectName
        self.filters = filters
        self.stream = stream
        self.output = output
        self.monotonicNow = monotonicNow
        self.sleep = sleep
        self.isCancelled = isCancelled
    }

    func run() -> CLIRunResult {
        do {
            let store = SQLiteStateStore(configuration: stateStoreConfiguration)
            if stream.cursor != nil || stream.watch || stream.clusterOnly {
                return try runStream(store: store)
            }
            return try runSnapshot(store: store)
        } catch let error as HostwrightEventStreamError {
            return Self.eventFailure(error, output: output)
        } catch {
            let exitCode = CLIExitCode.stateUnavailable
            let message = RuntimeRedactionPolicy.default.redact(String(describing: error))
            if output == .json {
                return CLIRunResult(
                    standardError: CLIJSON.error(
                        code: .stateStoreUnavailable,
                        message: message,
                        exitCode: exitCode
                    ),
                    exitCode: exitCode.rawValue
                )
            }
            return CLIRunResult(
                standardError: "\(HostwrightErrorCode.stateStoreUnavailable.rawValue): \(message)\n",
                exitCode: exitCode.rawValue
            )
        }
    }

    private func runSnapshot(store: SQLiteStateStore) throws -> CLIRunResult {
        let stateDatabasePath = stateStoreConfiguration.databasePath
        let projectID = projectName.map { "project-\($0)" }
        var events = try store.events.loadAll()
            .filter { eventMatchesProject($0, projectID: projectID) }
            .filter { event in filters.type == nil || event.type == filters.type }
            .filter { event in filters.serviceName == nil || event.serviceName == filters.serviceName }
            .filter { event in filters.severity == nil || event.severity == filters.severity }
            .map { $0.redacted() }

        if filters.sort == .descending { events.reverse() }
        let pageSize = filters.limit ?? HostwrightEventStreamPage.defaultPageSize
        guard (1...HostwrightEventStreamPage.maximumPageSize).contains(pageSize) else {
            throw HostwrightEventStreamError.invalidFilter(
                "Event page size must be between 1 and \(HostwrightEventStreamPage.maximumPageSize)."
            )
        }
        let moreAvailable = events.count > pageSize
        if moreAvailable { events = Array(events.prefix(pageSize)) }

        if output == .json {
            return CLIRunResult(
                standardOutput: CLIJSON.events(
                    stateDatabasePath: stateDatabasePath,
                    projectName: projectName,
                    filters: filters,
                    events: events,
                    snapshotPageSize: pageSize,
                    snapshotMoreAvailable: moreAvailable
                )
            )
        }

        var lines = snapshotHeader(stateDatabasePath: stateDatabasePath, pageSize: pageSize)
        lines.append("More available: \(moreAvailable)")
        lines.append("")
        lines += render(events: events)
        lines.append("")
        return CLIRunResult(standardOutput: lines.joined(separator: "\n"))
    }

    private func runStream(store: SQLiteStateStore) throws -> CLIRunResult {
        let filter = HostwrightEventStreamFilter(
            projectID: projectName.map { "project-\($0)" },
            type: filters.type,
            serviceName: filters.serviceName,
            severity: filters.severity,
            clusterOnly: stream.clusterOnly
        )
        let pageSize = filters.limit ?? HostwrightEventStreamPage.defaultPageSize
        var cursor: String?
        if stream.cursor == HostwrightEventCursor.beginning {
            cursor = nil
        } else if let supplied = stream.cursor {
            cursor = try HostwrightEventCursor(token: supplied).token
        } else if stream.watch {
            cursor = try store.events.latestCursor()
        }

        var page = try store.events.streamPage(
            after: cursor,
            filter: filter,
            pageSize: pageSize
        )
        guard stream.watch, page.events.isEmpty, page.status != .retentionGap else {
            return renderStream(page, pageSize: pageSize)
        }

        let started = monotonicNow()
        let timeoutNanoseconds = UInt64(stream.timeoutSeconds) * 1_000_000_000
        let deadline = started.addingReportingOverflow(timeoutNanoseconds).overflow
            ? UInt64.max
            : started + timeoutNanoseconds
        while monotonicNow() < deadline {
            if isCancelled() { throw HostwrightEventStreamError.cancelled }
            sleep(Self.pollingIntervalSeconds)
            if isCancelled() { throw HostwrightEventStreamError.cancelled }
            page = try store.events.streamPage(
                after: page.nextCursor,
                filter: filter,
                pageSize: pageSize
            )
            if !page.events.isEmpty || page.status == .retentionGap {
                return renderStream(page, pageSize: pageSize)
            }
        }
        return renderStream(page.timedOut(), pageSize: pageSize)
    }

    func renderStream(_ page: HostwrightEventStreamPage, pageSize: Int) -> CLIRunResult {
        Self.renderStream(
            page, pageSize: pageSize, stateDatabasePath: stateStoreConfiguration.databasePath,
            projectName: projectName, filters: filters, stream: stream, output: output
        )
    }

    fileprivate static func renderStream(
        _ page: HostwrightEventStreamPage,
        pageSize: Int,
        stateDatabasePath: String? = nil,
        projectName: String? = nil,
        filters: EventFilters,
        stream: EventStreamCLIOptions,
        output: CLIOutputFormat,
        workerNode: UUID? = nil
    ) -> CLIRunResult {
        if output == .json {
            return CLIRunResult(
                standardOutput: CLIJSON.eventStream(
                    stateDatabasePath: stateDatabasePath,
                    projectName: projectName,
                    filters: filters,
                    pageSize: pageSize,
                    watch: stream.watch,
                    timeoutSeconds: stream.watch ? stream.timeoutSeconds : nil,
                    page: page,
                    clusterOnly: stream.clusterOnly,
                    workerNode: workerNode
                )
            )
        }

        var lines = [
            stream.clusterOnly ? "Hostwright cluster events" : "Hostwright event stream",
            "Schema: v\(HostwrightEventStreamPage.schemaVersion)",
            "Status: \(page.status.rawValue)",
            "Page size: \(pageSize)",
            "More available: \(page.moreAvailable)"
        ]
        if let workerNode { lines.insert("Worker: \(workerNode.uuidString.lowercased())", at: 2) }
        if let stateDatabasePath { lines.insert("State DB: \(stateDatabasePath)", at: 2) }
        if let projectName { lines.append("Project: \(projectName)") }
        if let gap = page.retentionGap {
            lines.append("Retention gap: requested cursor is no longer retained")
            lines.append("Earliest available cursor: \(gap.earliestAvailableCursor ?? "none")")
            lines.append("Latest available cursor: \(gap.latestAvailableCursor ?? "none")")
        }
        lines.append("")
        if page.events.isEmpty {
            lines.append("- none")
        } else {
            for record in page.events {
                let event = record.event
                lines.append(
                    "- \(record.position) \(event.timestamp) [\(event.severity.rawValue)] " +
                        "\(event.type) \(event.serviceName ?? "project"): " +
                        RuntimeRedactionPolicy.default.redact(event.message)
                )
                if stream.clusterOnly, let operation = record.clusterOperationUUID {
                    lines.append("  Cluster operation: \(operation.uuidString.lowercased())")
                }
                lines.append("  Event reference: \(record.eventReference)")
                lines.append("  Cursor: \(record.cursor)")
            }
        }
        lines.append("Next cursor: \(page.nextCursor ?? "none")")
        lines.append("")
        return CLIRunResult(standardOutput: lines.joined(separator: "\n"))
    }

    private func snapshotHeader(stateDatabasePath: String, pageSize: Int) -> [String] {
        var lines = [
            "Hostwright events",
            "State DB: \(stateDatabasePath)",
            "Page size: \(pageSize)"
        ]
        if let projectName { lines.append("Project: \(projectName)") }
        if filters != EventFilters() {
            lines.append("Sort: \(filters.sort.rawValue)")
            if let type = filters.type { lines.append("Type: \(type)") }
            if let serviceName = filters.serviceName { lines.append("Service: \(serviceName)") }
            if let severity = filters.severity { lines.append("Severity: \(severity.rawValue)") }
            if let limit = filters.limit { lines.append("Limit: \(limit)") }
        }
        return lines
    }

    private func render(events: [EventRecord]) -> [String] {
        if events.isEmpty { return ["- none"] }
        return events.map { event in
            "- \(event.timestamp) [\(event.severity.rawValue)] \(event.type) " +
                "\(event.serviceName ?? "project"): " +
                RuntimeRedactionPolicy.default.redact(event.message)
        }
    }

    private func eventMatchesProject(_ event: EventRecord, projectID: String?) -> Bool {
        guard let projectID else { return true }
        if event.projectID == projectID { return true }
        guard event.projectID == nil,
              event.type.hasPrefix("image.trust."),
              event.payloadJSONRedacted.utf8.count <= 65_536,
              let data = event.payloadJSONRedacted.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object["projectID"] as? String == projectID
    }

    fileprivate static func eventFailure(_ error: HostwrightEventStreamError, output: CLIOutputFormat) -> CLIRunResult {
        let exitCode: CLIExitCode
        switch error {
        case .invalidCursor, .invalidFilter:
            exitCode = .validation
        case .cursorIntegrityMismatch:
            exitCode = .stateUnavailable
        case .cancelled:
            exitCode = .partialFailure
        }
        let prefix = "\(error.code): "
        let detail = error.description.hasPrefix(prefix)
            ? String(error.description.dropFirst(prefix.count))
            : error.description
        let message = RuntimeRedactionPolicy.default.redact(detail)
        if output == .json {
            return CLIRunResult(
                standardError: CLIJSON.eventError(
                    code: error.code,
                    message: message,
                    exitCode: exitCode
                ),
                exitCode: exitCode.rawValue
            )
        }
        return CLIRunResult(
            standardError: "\(error.code): \(message)\n",
            exitCode: exitCode.rawValue
        )
    }
}

extension HostwrightCLI {
    static func runEvents(
        stateDatabasePath: String?, projectName: String?, filters: EventFilters,
        stream: EventStreamCLIOptions, output: CLIOutputFormat, environment: CLIEnvironment
    ) throws -> CLIRunResult {
        guard let worker = stream.workerNodeUUID else {
            return EventsCommandRunner(
                stateStoreConfiguration: try hostwrightStateStoreConfiguration(
                    explicitPath: stateDatabasePath, environment: environment
                ),
                projectName: projectName, filters: filters, stream: stream, output: output,
                monotonicNow: environment.eventWatchMonotonicNow,
                sleep: environment.eventWatchSleep, isCancelled: environment.eventWatchCancelled
            ).run()
        }
        guard environment.authorizedClusterEventWorker == worker, let repository = environment.clusterRemoteEvents else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Worker events require the authenticated control daemon.")
        }
        let pageSize = filters.limit ?? ClusterRemoteEventPage.maximumEvents
        let cursor = stream.cursor == HostwrightEventCursor.beginning ? nil : stream.cursor
        do {
            return try EventsCommandRunner.renderStream(
                repository.retainedPage(node: worker, after: cursor, pageSize: pageSize),
                pageSize: pageSize, filters: filters, stream: stream, output: output, workerNode: worker
            )
        } catch let error as HostwrightEventStreamError {
            return EventsCommandRunner.eventFailure(error, output: output)
        } catch ClusterRemoteEventError.eventDigestMismatch {
            return EventsCommandRunner.eventFailure(.cursorIntegrityMismatch, output: output)
        } catch ClusterRemoteEventError.unauthorizedNode {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "No retained cluster worker matched that UUID.")
        } catch {
            throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: "The daemon could not read retained worker events.")
        }
    }
}

extension CLICommand {
    static func eventsCommand(arguments: [String], clusterOnly: Bool = false) throws -> CLICommand {
        var stateDatabasePath: String?
        var projectName: String?
        var eventType: String?
        var serviceName: String?
        var severity: StateEventSeverity?
        var limit: Int?
        var sort: EventSortOrder = .ascending
        var cursor: String?
        var workerNode: UUID?
        var watch = false
        var timeoutSeconds = EventStreamCLIOptions.defaultTimeoutSeconds
        var timeoutSelected = false
        var output: CLIOutputFormat = .text
        var index = 1

        while index < arguments.count {
            switch arguments[index] {
            case "--node" where clusterOnly:
                guard workerNode == nil, index + 1 < arguments.count,
                      let parsed = UUID(uuidString: arguments[index + 1]) else {
                    throw CLIUsageError("cluster events --node requires one worker UUID.")
                }
                workerNode = parsed
                index += 2
            case "--state-db":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("events requires a value after --state-db.")
                }
                stateDatabasePath = arguments[index + 1]
                index += 2
            case "--project":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("events requires a value after --project.")
                }
                projectName = try eventFilterValue(arguments[index + 1], label: "project")
                index += 2
            case "--type":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("events requires a value after --type.")
                }
                eventType = try eventFilterValue(arguments[index + 1], label: "type")
                index += 2
            case "--service":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("events requires a value after --service.")
                }
                serviceName = try eventFilterValue(arguments[index + 1], label: "service")
                index += 2
            case "--severity":
                guard index + 1 < arguments.count, let parsed = StateEventSeverity(rawValue: arguments[index + 1]) else {
                    throw CLIUsageError("events --severity supports only 'info', 'warning', or 'error'.")
                }
                severity = parsed
                index += 2
            case "--limit":
                guard index + 1 < arguments.count,
                      let parsed = Int(arguments[index + 1]),
                      (1...HostwrightEventStreamPage.maximumPageSize).contains(parsed) else {
                    throw CLIUsageError(
                        "events --limit must be between 1 and \(HostwrightEventStreamPage.maximumPageSize)."
                    )
                }
                limit = parsed
                index += 2
            case "--sort":
                guard index + 1 < arguments.count, let parsed = EventSortOrder(rawValue: arguments[index + 1]) else {
                    throw CLIUsageError("events --sort supports only 'asc' or 'desc'.")
                }
                sort = parsed
                index += 2
            case "--cursor":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError("events requires a value after --cursor.")
                }
                let value = arguments[index + 1]
                guard !value.isEmpty,
                      value.utf8.count <= HostwrightEventCursor.maximumTokenBytes else {
                    throw CLIUsageError("events --cursor is empty or exceeds the cursor limit.")
                }
                cursor = value
                index += 2
            case "--watch":
                watch = true
                index += 1
            case "--timeout":
                guard index + 1 < arguments.count,
                      let parsed = Int(arguments[index + 1]),
                      (1...EventStreamCLIOptions.maximumTimeoutSeconds).contains(parsed) else {
                    throw CLIUsageError(
                        "events --timeout must be between 1 and \(EventStreamCLIOptions.maximumTimeoutSeconds) seconds."
                    )
                }
                timeoutSeconds = parsed
                timeoutSelected = true
                index += 2
            case "--output":
                output = try parseOutputValue(arguments: arguments, index: index, commandName: "events")
                index += 2
            default:
                throw CLIUsageError("events supports only --state-db, --project, --type, --service, --severity, --limit, --sort, --cursor, --watch, --timeout, and --output.")
            }
        }

        guard !timeoutSelected || watch else {
            throw CLIUsageError("events --timeout requires --watch.")
        }
        if clusterOnly, watch || sort != .ascending {
            throw CLIUsageError("cluster events supports forward cursor pages.")
        }
        if workerNode != nil {
            guard stateDatabasePath == nil, projectName == nil, serviceName == nil, eventType == nil, severity == nil else {
                throw CLIUsageError("cluster events --node reads one retained worker ledger and supports only --limit, --cursor, and --output.")
            }
            guard limit.map({ $0 <= ClusterRemoteEventPage.maximumEvents }) ?? true else {
                throw CLIUsageError("Worker event pages are limited to \(ClusterRemoteEventPage.maximumEvents) events.")
            }
        }
        guard (cursor == nil && !watch) || sort == .ascending else {
            throw CLIUsageError("events cursor and watch modes require --sort asc.")
        }

        return .events(
            stateDatabasePath: stateDatabasePath,
            projectName: projectName,
            filters: EventFilters(type: eventType, serviceName: serviceName, severity: severity, limit: limit, sort: sort),
            stream: EventStreamCLIOptions(
                cursor: cursor,
                watch: watch,
                timeoutSeconds: timeoutSeconds,
                clusterOnly: clusterOnly,
                workerNodeUUID: workerNode
            ),
            output: output
        )
    }

    private static func eventFilterValue(_ value: String, label: String) throws -> String {
        guard !value.isEmpty,
              value.utf8.count <= 255,
              value.range(of: "^[ -~]+$", options: .regularExpression) != nil else {
            throw CLIUsageError("events --\(label) must be printable text within 255 bytes.")
        }
        return value
    }
}

extension CLIJSON {
    static func eventStream(
        stateDatabasePath: String?,
        projectName: String?,
        filters: EventFilters,
        pageSize: Int,
        watch: Bool,
        timeoutSeconds: Int?,
        page: HostwrightEventStreamPage,
        clusterOnly: Bool = false,
        workerNode: UUID? = nil
    ) -> String {
        render([
            "kind": clusterOnly ? "cluster.events" : "events",
            "schemaVersion": HostwrightEventStreamPage.schemaVersion,
            "cursorSchemaVersion": HostwrightEventCursor.schemaVersion,
            "mode": watch ? "watch" : "cursor-page",
            "status": page.status.rawValue,
            "stateDatabasePath": stateDatabasePath as Any,
            "nodeUUID": workerNode?.uuidString.lowercased() as Any,
            "project": projectName as Any,
            "pageSize": pageSize,
            "timeoutSeconds": timeoutSeconds as Any,
            "moreAvailable": page.moreAvailable,
            "nextCursor": page.nextCursor as Any,
            "retentionGap": page.retentionGap.map { gap in
                [
                    "requestedCursor": gap.requestedCursor,
                    "earliestAvailableCursor": gap.earliestAvailableCursor as Any,
                    "latestAvailableCursor": gap.latestAvailableCursor as Any
                ].compactNilValues()
            } as Any,
            "filters": [
                "type": filters.type as Any,
                "serviceName": filters.serviceName as Any,
                "severity": filters.severity?.rawValue as Any,
                "limit": filters.limit as Any,
                "sort": filters.sort.rawValue
            ].compactNilValues(),
            "events": page.events.map { record in
                let event = record.event
                return [
                    "position": record.position,
                    "cursor": record.cursor,
                    "eventReference": record.eventReference,
                    "eventClass": record.eventClass.rawValue,
                    "operationReferences": record.operationReferences,
                    "clusterOperationUUID": (clusterOnly ? record.clusterOperationUUID?.uuidString.lowercased() : nil) as Any,
                    "auditReference": record.auditReference as Any,
                    "id": event.id,
                    "timestamp": event.timestamp,
                    "severity": event.severity.rawValue,
                    "type": event.type,
                    "source": event.source,
                    "projectID": event.projectID as Any,
                    "serviceName": event.serviceName as Any,
                    "runtimeAdapter": event.runtimeAdapter as Any,
                    "message": RuntimeRedactionPolicy.default.redact(event.message),
                    "payloadJSONRedacted": RuntimeRedactionPolicy.default.redact(
                        event.payloadJSONRedacted
                    )
                ].compactNilValues()
            }
        ].compactNilValues())
    }
}
