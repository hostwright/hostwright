import Combine
import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightControlTransport
import HostwrightCore
import HostwrightRuntime

@MainActor
public final class DesktopOperationsModel: ObservableObject {
    @Published public private(set) var connectionState: DesktopConnectionState
    @Published public private(set) var daemonHealth: DesktopDaemonHealth?
    @Published public private(set) var projects: [DesktopProjectStatus] = []
    @Published public private(set) var events: [DesktopEvent] = []
    @Published public private(set) var logChunks: [DesktopLogChunk] = []
    @Published public private(set) var lastFailure: DesktopControlFailure?
    @Published public private(set) var isEventStreamRunning = false
    @Published public private(set) var isLogStreamRunning = false
    @Published public private(set) var lifecycleState: DesktopLifecycleState = .idle
    @Published public private(set) var selectedManifestPath: String?
    @Published public private(set) var clusterNodes: [DesktopClusterNode] = []
    @Published public private(set) var clusterNextNodeName: String?
    @Published public private(set) var clusterPlacement: DesktopClusterProjectPlacement?
    @Published public private(set) var clusterReview: DesktopClusterReview?
    @Published public private(set) var clusterFailure: DesktopControlFailure?
    @Published public private(set) var clusterPlacementFailure: DesktopControlFailure?
    @Published public private(set) var isClusterBusy = false

    public let endpoint: DesktopControlEndpoint?
    private let api: DesktopControlAPIClient
    private let reconnectDelaysMilliseconds: [UInt64]
    private var reconnectTask: Task<Void, Never>?
    private var connectionID: UUID?
    private var refreshTask: Task<Void, Never>?
    private var refreshID: UUID?
    private var eventTask: Task<Void, Never>?
    private var eventID: UUID?
    private var logTask: Task<Void, Never>?
    private var logID: UUID?
    private var lifecycleTask: Task<Void, Never>?
    private var lifecycleID: UUID?
    private var lifecycleCancellation: PersistentControlRequestCancellation?
    private var lifecycleProject: DesktopProjectStatus?
    private var manifestSelectionID = UUID()
    @Published public private(set) var clusterSelection: String?
    private var clusterTask: Task<Void, Never>?
    private var clusterRequestID: UUID?
    private var clusterCancellation: PersistentControlRequestCancellation?
    private var clusterMutationInFlight = false

    public init(
        endpoint: DesktopControlEndpoint? = nil,
        transport: any DesktopControlTransport,
        authorizationScope: @escaping @Sendable (
            CLICommand, [String]
        ) throws -> CLIControlAuthorizationScope = HostwrightCommandTransportEnvironment.live.authorizationScope,
        reconnectDelaysMilliseconds: [UInt64] = [250, 1_000, 2_000, 5_000]
    ) {
        self.endpoint = endpoint
        self.api = DesktopControlAPIClient(transport: transport, authorizationScope: authorizationScope)
        self.reconnectDelaysMilliseconds = reconnectDelaysMilliseconds.isEmpty
            ? [1_000]
            : reconnectDelaysMilliseconds.map { min($0, 60_000) }
        self.connectionState = .disconnected
    }

    public func selectManifest(at path: String) {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard standardized == path, path.hasPrefix("/") else {
            record(error: DesktopControlFailure(
                code: "manifest.invalidPath",
                message: "Choose an absolute local manifest path."
            ))
            return
        }
        invalidateLifecycleForConnectionChange()
        invalidateClusterSelection()
        cancelEventStream()
        cancelLogStream(clearBuffer: true)
        projects = []
        selectedManifestPath = path
        manifestSelectionID = UUID()
        switch connectionState {
        case .connected:
            refreshStatus()
        case .connecting, .reconnecting:
            connect()
        case .disconnected, .unavailable:
            connect()
        }
    }

    public func clearSelectedManifest() {
        invalidateLifecycleForConnectionChange()
        invalidateClusterSelection()
        cancelEventStream()
        cancelLogStream(clearBuffer: true)
        projects = []
        selectedManifestPath = nil
        manifestSelectionID = UUID()
        refreshStatus()
    }

    public static func live(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Self {
        do {
            let endpoint = try DesktopControlEndpoint.discover(
                homeDirectory: homeDirectory,
                environment: environment
            )
            return Self(
                endpoint: endpoint,
                transport: PersistentDesktopControlTransport(endpoint: endpoint)
            )
        } catch {
            let failure = DesktopControlFailure(
                code: "discovery.invalidEndpoint",
                message: "Hostwright's local control endpoint is unavailable."
            )
            return Self(
                transport: UnavailableDesktopControlTransport(failure: failure),
                initialFailure: failure
            )
        }
    }

    private init(
        transport: any DesktopControlTransport,
        initialFailure: DesktopControlFailure
    ) {
        self.endpoint = nil
        self.api = DesktopControlAPIClient(transport: transport)
        self.reconnectDelaysMilliseconds = [1_000]
        self.connectionState = .unavailable(initialFailure)
        self.lastFailure = initialFailure
    }

    public func connect() {
        invalidateLifecycleForConnectionChange()
        invalidateClusterSelection(connectionChanging: true)
        cancelEventStream()
        cancelLogStream()
        cancelStatusRefresh()
        projects = []
        reconnectTask?.cancel()
        let connectionID = UUID()
        self.connectionID = connectionID
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.connectionID == connectionID {
                    self.reconnectTask = nil
                    self.connectionID = nil
                }
            }
            await self.connectOnce(connectionID: connectionID)
        }
    }

    public func reconnect() {
        invalidateLifecycleForConnectionChange()
        invalidateClusterSelection(connectionChanging: true)
        cancelEventStream()
        cancelLogStream()
        cancelStatusRefresh()
        projects = []
        reconnectTask?.cancel()
        let connectionID = UUID()
        self.connectionID = connectionID
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.connectionID == connectionID {
                    self.reconnectTask = nil
                    self.connectionID = nil
                }
            }
            for (index, delay) in reconnectDelaysMilliseconds.enumerated() {
                guard !Task.isCancelled, self.connectionID == connectionID else { return }
                if index > 0 {
                    connectionState = .reconnecting(
                        attempt: index + 1,
                        delayMilliseconds: delay
                    )
                    do {
                        try await Task.sleep(nanoseconds: delay * 1_000_000)
                    } catch {
                        return
                    }
                }
                await connectOnce(connectionID: connectionID)
                guard !Task.isCancelled, self.connectionID == connectionID else { return }
                if case .connected = connectionState {
                    return
                }
            }
        }
    }

    public func disconnect() {
        invalidateLifecycleForConnectionChange()
        invalidateClusterSelection(connectionChanging: true)
        reconnectTask?.cancel()
        connectionID = nil
        cancelStatusRefresh()
        cancelEventStream()
        cancelLogStream()
        reconnectTask = nil
        connectionState = .disconnected
    }

    public func previewLifecycle(
        _ action: DesktopLifecycleAction,
        manifestPath: String
    ) {
        guard case .connected = connectionState else {
            record(error: DesktopControlFailure(
                code: "lifecycle.disconnected",
                message: "Connect to the local daemon before reviewing a lifecycle action."
            ))
            return
        }
        guard lifecycleTask == nil else { return }
        switch lifecycleState {
        case .awaitingConfirmation, .executing, .previewing:
            return
        case .idle, .succeeded, .cancelled:
            break
        }
        guard let project = projects.first(where: {
            $0.manifestPath == manifestPath && $0.manifestIsValid
        }) else {
            record(error: DesktopControlFailure(
                code: "lifecycle.invalidManifestSelection",
                message: "Select the daemon's current valid manifest before reviewing this action."
            ))
            return
        }

        let lifecycleID = UUID()
        let cancellation = PersistentControlRequestCancellation()
        let api = self.api
        self.lifecycleID = lifecycleID
        self.lifecycleCancellation = cancellation
        self.lifecycleProject = project
        lifecycleState = .previewing(action)
        lastFailure = nil
        lifecycleTask = Task { [weak self] in
            let request = Task.detached {
                try api.lifecyclePreview(
                    action: action,
                    manifestPath: project.manifestPath,
                    authorizationProjectID: Self.authorizationProjectID(for: project),
                    cancellation: cancellation
                )
            }
            defer {
                request.cancel()
                if let self, self.lifecycleID == lifecycleID {
                    self.lifecycleTask = nil
                    self.lifecycleCancellation = nil
                }
            }
            do {
                let plan = try await withTaskCancellationHandler(operation: {
                    try await request.value
                }, onCancel: {
                    cancellation.cancel()
                    request.cancel()
                })
                guard !Task.isCancelled, let self, self.lifecycleID == lifecycleID,
                      case .connected = self.connectionState else { return }
                guard self.projects.contains(where: { Self.matchesLifecycleProject($0, project) }),
                      plan.projectName == project.name else {
                    self.lifecycleState = .idle
                    self.record(error: Self.staleLifecycleFailure)
                    return
                }
                self.lifecycleState = .awaitingConfirmation(plan)
            } catch {
                guard !Task.isCancelled, let self, self.lifecycleID == lifecycleID else { return }
                self.lifecycleState = .idle
                self.record(error: Self.failure(from: error))
            }
        }
    }

    public func confirmLifecycle(planSHA256: String) {
        guard case .connected = connectionState,
              case .awaitingConfirmation(let plan) = lifecycleState,
              plan.planSHA256 == planSHA256,
              projects.contains(where: { project in
                  project.manifestPath == plan.manifestPath && project.manifestIsValid
                      && lifecycleProject.map { Self.matchesLifecycleProject(project, $0) } == true
              }),
              lifecycleTask == nil else {
            if case .awaitingConfirmation = lifecycleState {
                lifecycleState = .idle
                record(error: DesktopControlFailure(
                    code: "lifecycle.staleConfirmation",
                    message: "The lifecycle plan is stale. Review a fresh plan before confirming."
                ))
            }
            return
        }

        let lifecycleID = UUID()
        let cancellation = PersistentControlRequestCancellation()
        let api = self.api
        guard let project = projects.first(where: {
            $0.manifestPath == plan.manifestPath && $0.manifestIsValid
        }) else {
            lifecycleState = .idle
            record(error: DesktopControlFailure(
                code: "lifecycle.staleConfirmation",
                message: "The lifecycle plan is stale. Review a fresh plan before confirming."
            ))
            return
        }
        let authorizationProjectID = Self.authorizationProjectID(for: project)
        self.lifecycleID = lifecycleID
        self.lifecycleCancellation = cancellation
        lifecycleState = .executing(plan)
        lastFailure = nil
        lifecycleTask = Task { [weak self] in
            let request = Task.detached {
                try api.executeLifecycle(
                    plan: plan,
                    authorizationProjectID: authorizationProjectID,
                    cancellation: cancellation
                )
            }
            defer {
                request.cancel()
                if let self, self.lifecycleID == lifecycleID {
                    self.lifecycleTask = nil
                    self.lifecycleCancellation = nil
                }
            }
            do {
                let result = try await withTaskCancellationHandler(operation: {
                    try await request.value
                }, onCancel: {
                    cancellation.cancel()
                    request.cancel()
                })
                guard !Task.isCancelled, let self, self.lifecycleID == lifecycleID,
                      case .connected = self.connectionState else { return }
                self.lifecycleState = .succeeded(result)
                self.refreshStatus()
            } catch {
                guard !Task.isCancelled, let self, self.lifecycleID == lifecycleID else { return }
                self.lifecycleState = .idle
                self.record(error: Self.failure(from: error))
            }
        }
    }

    public func cancelLifecycle() {
        let action: DesktopLifecycleAction?
        switch lifecycleState {
        case .previewing(let value), .cancelled(let value): action = value
        case .awaitingConfirmation(let plan), .executing(let plan): action = plan.action
        case .succeeded(let result): action = result.action
        case .idle: action = nil
        }
        lifecycleCancellation?.cancel()
        lifecycleTask?.cancel()
        lifecycleTask = nil
        lifecycleID = nil
        lifecycleCancellation = nil
        lifecycleProject = nil
        lifecycleState = action.map(DesktopLifecycleState.cancelled) ?? .idle
    }

    var lifecycleTaskForTesting: Task<Void, Never>? {
        lifecycleTask
    }

    public func refreshStatus() {
        refreshTask?.cancel()
        let refreshID = UUID()
        self.refreshID = refreshID
        let api = self.api
        let manifestPath = selectedManifestPath
        let manifestSelectionID = self.manifestSelectionID
        if manifestPath != nil { projects = [] }
        refreshTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let request = Task.detached {
                try Task.checkCancellation()
                return try api.projectStatus(manifestPath: manifestPath)
            }
            defer {
                request.cancel()
                if let self, self.refreshID == refreshID {
                    self.refreshTask = nil
                    self.refreshID = nil
                }
            }
            do {
                let project = try await withTaskCancellationHandler(operation: {
                    try await request.value
                }, onCancel: {
                    request.cancel()
                })
                guard !Task.isCancelled, let self, self.refreshID == refreshID,
                      self.manifestSelectionID == manifestSelectionID else { return }
                self.apply(project: project)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.refreshID == refreshID,
                      self.manifestSelectionID == manifestSelectionID else { return }
                self.record(error: Self.failure(from: error))
            }
        }
    }

    var statusRefreshTaskForTesting: Task<Void, Never>? {
        refreshTask
    }

    var connectionTaskForTesting: Task<Void, Never>? {
        reconnectTask
    }

    public func startEventStream(filter: DesktopEventFilter = .init()) {
        cancelEventStream()
        let eventID = UUID()
        self.eventID = eventID
        isEventStreamRunning = true
        let api = self.api
        eventTask = Task { [weak self] in
            let reader = Task.detached {
                try Self.readEvents(api: api, filter: filter)
            }
            defer {
                reader.cancel()
                if let self, self.eventID == eventID {
                    self.eventTask = nil
                    self.eventID = nil
                    self.isEventStreamRunning = false
                }
            }
            do {
                let values = try await withTaskCancellationHandler(operation: {
                    try await reader.value
                }, onCancel: {
                    reader.cancel()
                })
                guard !Task.isCancelled, let self, self.eventID == eventID else { return }
                self.events = Array(values.suffix(500))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.eventID == eventID else { return }
                self.record(error: Self.failure(from: error))
            }
        }
    }

    public func openLogStream(for serviceID: String, tail: Int = 100) {
        cancelLogStream()
        guard let project = projects.first,
            let service = project.services.first(where: { $0.id == serviceID }),
            service.resourceIdentifier != nil
        else {
            record(error: DesktopControlFailure(
                code: "logs.unavailable",
                message: "This service has no observed runtime resource for logs."
            ))
            return
        }
        guard (1...1_000).contains(tail) else {
            record(error: DesktopControlFailure(
                code: "logs.invalidRequest",
                message: "The requested log tail is outside the supported bound."
            ))
            return
        }
        let logID = UUID()
        self.logID = logID
        isLogStreamRunning = true
        logChunks = []
        let api = self.api
        let manifestPath = project.manifestPath
        logTask = Task { [weak self] in
            let reader = Task.detached {
                try Self.readLogs(
                    api: api,
                    manifestPath: manifestPath,
                    serviceName: serviceID,
                    tail: tail
                )
            }
            defer {
                reader.cancel()
                if let self, self.logID == logID {
                    self.logTask = nil
                    self.logID = nil
                    self.isLogStreamRunning = false
                }
            }
            do {
                let values = try await withTaskCancellationHandler(operation: {
                    try await reader.value
                }, onCancel: {
                    reader.cancel()
                })
                guard !Task.isCancelled, let self, self.logID == logID else { return }
                self.logChunks = values
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.logID == logID else { return }
                self.record(error: Self.failure(from: error))
            }
        }
    }

    public func cancelEventStream() {
        eventTask?.cancel()
        eventTask = nil
        eventID = nil
        isEventStreamRunning = false
    }

    public func cancelLogStream(clearBuffer: Bool = false) {
        logTask?.cancel()
        logTask = nil
        logID = nil
        isLogStreamRunning = false
        if clearBuffer { logChunks = [] }
    }

    var eventStreamTaskForTesting: Task<Void, Never>? {
        eventTask
    }

    var logStreamTaskForTesting: Task<Void, Never>? {
        logTask
    }

    private func connectOnce(connectionID: UUID) async {
        guard !Task.isCancelled, self.connectionID == connectionID else { return }
        connectionState = .connecting
        let api = self.api
        let manifestPath = selectedManifestPath
        let manifestSelectionID = self.manifestSelectionID
        let healthRequest = Task.detached {
            try Task.checkCancellation()
            return try api.daemonHealth()
        }
        defer { healthRequest.cancel() }
        do {
            let health = try await withTaskCancellationHandler(operation: {
                try await healthRequest.value
            }, onCancel: {
                healthRequest.cancel()
            })
            guard !Task.isCancelled, self.connectionID == connectionID,
                  self.manifestSelectionID == manifestSelectionID else { return }
            daemonHealth = health
            connectionState = .connected
            let statusRequest = Task.detached {
                try Task.checkCancellation()
                return try api.projectStatus(manifestPath: manifestPath)
            }
            defer { statusRequest.cancel() }
            do {
                let project = try await withTaskCancellationHandler(operation: {
                    try await statusRequest.value
                }, onCancel: {
                    statusRequest.cancel()
                })
                guard !Task.isCancelled, self.connectionID == connectionID,
                      self.manifestSelectionID == manifestSelectionID else { return }
                apply(project: project)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.connectionID == connectionID,
                      self.manifestSelectionID == manifestSelectionID else { return }
                record(error: Self.failure(from: error))
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, self.connectionID == connectionID,
                  self.manifestSelectionID == manifestSelectionID else { return }
            let statusRequest = Task.detached {
                try Task.checkCancellation()
                return try api.projectStatus(manifestPath: manifestPath)
            }
            defer { statusRequest.cancel() }
            do {
                let project = try await withTaskCancellationHandler(operation: {
                    try await statusRequest.value
                }, onCancel: {
                    statusRequest.cancel()
                })
                guard !Task.isCancelled, self.connectionID == connectionID,
                      self.manifestSelectionID == manifestSelectionID else { return }
                apply(project: project)
                connectionState = .connected
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.connectionID == connectionID,
                      self.manifestSelectionID == manifestSelectionID else { return }
                let failure = Self.failure(from: error)
                connectionState = .unavailable(failure)
                lastFailure = failure
            }
        }
    }

    private func apply(project: DesktopProjectStatus) {
        let reviewIsStale: Bool
        if case .awaitingConfirmation = lifecycleState, let lifecycleProject {
            reviewIsStale = !Self.matchesLifecycleProject(project, lifecycleProject)
        } else {
            reviewIsStale = false
        }
        if reviewIsStale { invalidateLifecycleForConnectionChange() }
        if let previous = projects.first,
           previous.manifestPath != project.manifestPath
                || previous.services.count != project.services.count
                || !zip(previous.services, project.services).allSatisfy({ pair in
                    pair.0.id == pair.1.id && pair.0.resourceIdentifier == pair.1.resourceIdentifier
                }) {
            cancelLogStream(clearBuffer: true)
        }
        projects = [project]
        lastFailure = reviewIsStale ? Self.staleLifecycleFailure : nil
    }

    nonisolated private static func matchesLifecycleProject(
        _ current: DesktopProjectStatus,
        _ reviewed: DesktopProjectStatus
    ) -> Bool {
        current.id == reviewed.id && current.manifestPath == reviewed.manifestPath
            && current.manifestIsValid && current.planHash == reviewed.planHash
    }

    nonisolated private static var staleLifecycleFailure: DesktopControlFailure {
        DesktopControlFailure(
            code: "lifecycle.staleConfirmation",
            message: "The lifecycle plan is stale. Review a fresh plan before confirming."
        )
    }

    nonisolated private static func authorizationProjectID(
        for project: DesktopProjectStatus
    ) -> String {
        HostwrightResourceUUID.legacy(kind: "project", identifier: project.id)
    }

    private func invalidateLifecycleForConnectionChange() {
        lifecycleCancellation?.cancel()
        lifecycleTask?.cancel()
        lifecycleTask = nil
        lifecycleID = nil
        lifecycleCancellation = nil
        lifecycleProject = nil
        lifecycleState = .idle
    }

    private func cancelStatusRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshID = nil
    }

    private func record(error: DesktopControlFailure) {
        lastFailure = error
        if error.code.hasPrefix("transport.") || error.code.hasPrefix("discovery.") {
            connectionState = .unavailable(error)
        }
    }

    nonisolated private static func readEvents(
        api: DesktopControlAPIClient,
        filter: DesktopEventFilter
    ) throws -> [DesktopEvent] {
        let request = try filter.controlStreamRequest()
        let session = try api.connectSession()
        let streamID = "desktop-events-\(UUID().uuidString.lowercased())"
        var terminal = false
        defer {
            if !terminal {
                try? session.cancel(streamID: streamID)
            }
            session.close()
        }
        try session.openStream(
            streamID: streamID,
            request: request,
            cursor: filter.cursor,
            initialCredit: 32
        )

        var values: [DesktopEvent] = []
        while !Task.isCancelled {
            let frame: StreamFrame
            do {
                frame = try session.nextFrame(
                    streamID: streamID,
                    timeoutMilliseconds: 1_000
                )
            } catch PersistentControlClientError.deadlineExceeded {
                continue
            }
            switch frame.kind {
            case .open, .heartbeat, .ack:
                continue
            case .data:
                guard let payload = frame.payload else {
                    throw DesktopControlFailure(
                        code: "events.invalidFrame",
                        message: "The event stream returned an empty data frame."
                    )
                }
                values.append(try decodeEvent(payload))
                try session.acknowledge(
                    streamID: streamID,
                    credit: 1,
                    cursor: frame.cursor
                )
            case .end:
                terminal = true
                return values
            case .gap:
                terminal = true
                throw gapFailure(frame)
            case .error:
                terminal = true
                throw frameFailure(frame, fallbackCode: "events.streamFailed")
            case .cancel:
                terminal = true
                throw DesktopControlFailure(
                    code: "events.cancelled",
                    message: "The event stream was cancelled by the daemon."
                )
            }
        }
        throw CancellationError()
    }

    nonisolated private static func readLogs(
        api: DesktopControlAPIClient,
        manifestPath: String,
        serviceName: String,
        tail: Int
    ) throws -> [DesktopLogChunk] {
        let request = try api.logStreamRequest(
            manifestPath: manifestPath,
            serviceName: serviceName,
            tail: tail
        )
        let session = try api.connectSession()
        let streamID = "desktop-logs-\(UUID().uuidString.lowercased())"
        var terminal = false
        defer {
            if !terminal {
                try? session.cancel(streamID: streamID)
            }
            session.close()
        }
        try session.openStream(
            streamID: streamID,
            request: request,
            cursor: nil,
            initialCredit: 16
        )

        var values: [DesktopLogChunk] = []
        var byteCount = 0
        while !Task.isCancelled {
            let frame: StreamFrame
            do {
                frame = try session.nextFrame(
                    streamID: streamID,
                    timeoutMilliseconds: 1_000
                )
            } catch PersistentControlClientError.deadlineExceeded {
                continue
            }
            switch frame.kind {
            case .open, .heartbeat, .ack:
                continue
            case .data:
                guard let payload = frame.payload else {
                    throw DesktopControlFailure(
                        code: "logs.invalidFrame",
                        message: "The log stream returned an empty data frame."
                    )
                }
                let chunk = try decodeLogChunk(payload)
                byteCount += chunk.text.utf8.count
                guard byteCount <= 4 * 1_024 * 1_024 else {
                    throw DesktopControlFailure(
                        code: "logs.responseTooLarge",
                        message: "The bounded log response exceeded the desktop buffer limit."
                    )
                }
                values.append(chunk)
                try session.acknowledge(
                    streamID: streamID,
                    credit: 1,
                    cursor: frame.cursor
                )
            case .end:
                terminal = true
                return values
            case .gap:
                terminal = true
                throw gapFailure(frame)
            case .error:
                terminal = true
                throw frameFailure(frame, fallbackCode: "logs.streamFailed")
            case .cancel:
                terminal = true
                throw DesktopControlFailure(
                    code: "logs.cancelled",
                    message: "The log stream was cancelled by the daemon."
                )
            }
        }
        throw CancellationError()
    }

    nonisolated private static func decodeEvent(_ payload: ControlPlaneJSONValue) throws -> DesktopEvent {
        do {
            let value = try decode(WireEvent.self, from: payload)
            return DesktopEvent(
                id: value.id,
                position: value.position,
                timestamp: value.timestamp,
                severity: value.severity,
                type: value.type,
                source: value.source,
                projectID: value.projectID,
                serviceName: value.serviceName,
                runtimeAdapter: value.runtimeAdapter,
                message: value.message,
                payloadJSONRedacted: value.payloadJSONRedacted,
                eventReference: value.eventReference,
                operationReferences: value.operationReferences
            )
        } catch {
            throw DesktopControlFailure(
                code: "events.invalidPayload",
                message: "The event stream returned an invalid event payload."
            )
        }
    }

    nonisolated private static func decodeLogChunk(_ payload: ControlPlaneJSONValue) throws -> DesktopLogChunk {
        do {
            let value = try decode(WireLogChunk.self, from: payload)
            guard value.encoding == "base64", let data = Data(base64Encoded: value.payload) else {
                throw DesktopControlFailure(
                    code: "logs.invalidPayload",
                    message: "The log stream returned an unsupported payload encoding."
                )
            }
            return DesktopLogChunk(
                id: value.ordinal,
                text: String(decoding: data, as: UTF8.self)
            )
        } catch let failure as DesktopControlFailure {
            throw failure
        } catch {
            throw DesktopControlFailure(
                code: "logs.invalidPayload",
                message: "The log stream returned an invalid log payload."
            )
        }
    }

    nonisolated private static func decode<T: Decodable>(
        _ type: T.Type,
        from value: ControlPlaneJSONValue
    ) throws -> T {
        try JSONDecoder().decode(type, from: ControlPlaneCanonicalJSON.encode(value))
    }

    nonisolated private static func gapFailure(_ frame: StreamFrame) -> DesktopControlFailure {
        let reason: String
        if let payload = frame.payload,
            let gap = try? decode(ControlStreamGap.self, from: payload),
            gap.reason.range(of: "^[A-Za-z0-9._:-]{1,128}$", options: .regularExpression) != nil
        {
            reason = gap.reason
        } else {
            reason = "unknown"
        }
        return DesktopControlFailure(
            code: "stream.cursorGap",
            message: "The stream cursor is no longer replayable (\(reason))."
        )
    }

    nonisolated private static func frameFailure(
        _ frame: StreamFrame,
        fallbackCode: String
    ) -> DesktopControlFailure {
        DesktopControlFailure(
            code: safeCode(frame.error?.code, fallback: fallbackCode),
            message: redactedMessage(
                frame.error?.message,
                fallback: "The daemon stream failed safely."
            )
        )
    }

    nonisolated private static func failure(from error: Error) -> DesktopControlFailure {
        if let failure = error as? DesktopControlFailure {
            return failure
        }
        if let transportError = error as? PersistentControlClientError {
            let code: String
            switch transportError {
            case .unsafeSocket: code = "transport.unsafeSocket"
            case .connectionFailed: code = "transport.connectionFailed"
            case .serverBindingMismatch: code = "transport.serverBindingMismatch"
            case .credentialRequired: code = "transport.credentialRequired"
            case .invalidResponse: code = "transport.invalidResponse"
            case .concurrencyLimit: code = "transport.concurrencyLimit"
            case .streamLimit: code = "transport.streamLimit"
            case .deadlineExceeded: code = "transport.deadlineExceeded"
            case .connectionClosed: code = "transport.connectionClosed"
            }
            return DesktopControlFailure(
                code: code,
                message: "The local Hostwright control connection is unavailable."
            )
        }
        return DesktopControlFailure(
            code: "control.clientFailure",
            message: "The local Hostwright control request could not complete."
        )
    }

    nonisolated private static func safeCode(_ value: String?, fallback: String) -> String {
        guard let value,
            value.range(of: "^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$", options: .regularExpression) != nil
        else { return fallback }
        return value
    }

    nonisolated private static func redactedMessage(_ value: String?, fallback: String) -> String {
        let source = value ?? fallback
        let redacted = RuntimeRedactionPolicy.default
            .redact(source)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !redacted.isEmpty else { return fallback }
        return String(redacted.prefix(256))
    }
}

public extension DesktopEventFilter {
    func controlStreamRequest() throws -> ControlStreamOpenRequest {
        var fields: [String: ControlPlaneJSONValue] = [:]
        try addString(projectID, key: "projectID", to: &fields)
        try addString(type, key: "type", to: &fields)
        try addString(serviceName, key: "serviceName", to: &fields)
        if let severity {
            guard ["info", "warning", "error"].contains(severity) else {
                throw DesktopControlFailure(
                    code: "events.invalidFilter",
                    message: "The event severity filter is unsupported."
                )
            }
            fields["severity"] = .string(severity)
        }
        if let maximumEvents {
            guard (1...1_001).contains(maximumEvents) else {
                throw DesktopControlFailure(
                    code: "events.invalidFilter",
                    message: "The event limit is outside the supported bound."
                )
            }
            fields["maximumEvents"] = .integer(Int64(maximumEvents))
        }
        guard !waitForFirst || endAfterSnapshot else {
            throw DesktopControlFailure(
                code: "events.invalidFilter",
                message: "Waiting for the first event requires a bounded snapshot."
            )
        }
        fields["endAfterSnapshot"] = .bool(endAfterSnapshot)
        fields["waitForFirst"] = .bool(waitForFirst)
        if let cursor {
            guard !cursor.isEmpty, cursor.utf8.count <= ControlPlaneContract.maximumStreamCursorBytes else {
                throw DesktopControlFailure(
                    code: "events.invalidFilter",
                    message: "The event cursor is outside the supported bound."
                )
            }
        }
        return ControlStreamOpenRequest(
            source: .events,
            filter: fields.isEmpty ? nil : .object(fields)
        )
    }

    private func addString(
        _ value: String?,
        key: String,
        to fields: inout [String: ControlPlaneJSONValue]
    ) throws {
        guard let value else { return }
        guard !value.isEmpty, value.utf8.count <= 256,
            !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw DesktopControlFailure(
                code: "events.invalidFilter",
                message: "The event filter contains an invalid value."
            )
        }
        fields[key] = .string(value)
    }
}

private struct WireEvent: Decodable {
    let position: Int64
    let id: String
    let timestamp: String
    let severity: String
    let type: String
    let source: String
    let projectID: String?
    let serviceName: String?
    let runtimeAdapter: String?
    let message: String
    let payloadJSONRedacted: String
    let eventReference: String
    let operationReferences: [String]
}

private struct WireLogChunk: Decodable {
    let ordinal: Int64
    let encoding: String
    let payload: String
}

private struct UnavailableDesktopControlTransport: DesktopControlTransport {
    let failure: DesktopControlFailure

    func send(_ request: ControlRequestEnvelope) throws -> ControlResponseEnvelope {
        throw failure
    }

    func connectSession() throws -> any DesktopControlSession {
        throw failure
    }
}

extension DesktopOperationsModel {
    public func refreshCluster(project: String? = nil) {
        guard !clusterMutationInFlight else { return }
        cancelClusterRequest()
        clusterSelection = project
        clusterNodes = []
        clusterNextNodeName = nil
        clusterPlacement = nil
        clusterReview = nil
        clusterFailure = nil
        clusterPlacementFailure = nil
        guard requireClusterConnection() else { return }

        runClusterRequest { api, cancellation in
            let roster = Result { try api.clusterNodes(cancellation: cancellation) }
                .mapError(Self.failure(from:))
            try Task.checkCancellation()
            let placement = project.map { project in
                Result { try api.clusterPlacement(project: project, cancellation: cancellation) }
                    .mapError(Self.failure(from:))
            }
            return (roster, placement)
        } receive: { model, result in
            switch result.0 {
            case .success(let page):
                model.clusterNodes = page.nodes
                model.clusterNextNodeName = page.nextName
            case .failure(let failure):
                model.clusterFailure = failure
            }
            switch result.1 {
            case .success(let page): model.clusterPlacement = page
            case .failure(let failure): model.clusterPlacementFailure = failure
            case nil: break
            }
        }
    }

    public func loadMoreClusterNodes() {
        guard !isClusterBusy, let cursor = clusterNextNodeName, requireClusterConnection() else { return }
        clusterFailure = nil
        runClusterRequest { api, cancellation in
            try api.clusterNodes(after: cursor, cancellation: cancellation)
        } receive: { model, page in
            let nodes = model.clusterNodes + page.nodes
            guard nodes.count <= DesktopControlAPIClient.maximumClusterRosterEntries,
                  Set(nodes.map(\.nodeUUID)).count == nodes.count else {
                model.rejectClusterRosterPage(Self.clusterStateChanged())
                return
            }
            model.clusterNodes = nodes
            model.clusterNextNodeName = page.nextName
        } fail: { model, failure in
            model.rejectClusterRosterPage(failure)
        }
    }

    private func rejectClusterRosterPage(_ failure: DesktopControlFailure) {
        clusterNodes = []
        clusterNextNodeName = nil
        clusterReview = nil
        clusterFailure = failure
    }

    public func loadMoreClusterPlacements() {
        guard !isClusterBusy, let current = clusterPlacement, let offset = current.nextReplicaOffset,
              requireClusterConnection() else { return }
        clusterPlacementFailure = nil
        runClusterRequest { api, cancellation in
            try api.clusterPlacement(project: current.projectUUID.uuidString.lowercased(), fromReplica: offset, cancellation: cancellation)
        } receive: { model, page in
            let combined = current.replicas + page.replicas
            guard page.operationUUID == current.operationUUID, page.projectUUID == current.projectUUID,
                  page.projectName == current.projectName,
                  Set(combined.map(\.placementID)).count == combined.count,
                  Set(combined.map(\.coordinate)).count == combined.count else {
                model.clusterPlacement = nil
                if model.clusterReview?.action == .drain { model.clusterReview = nil }
                model.clusterPlacementFailure = Self.clusterStateChanged()
                return
            }
            model.clusterPlacement = DesktopClusterProjectPlacement(
                projectUUID: current.projectUUID, projectName: current.projectName, operationUUID: current.operationUUID,
                replicas: combined, nextReplicaOffset: page.nextReplicaOffset
            )
        } fail: { model, failure in
            model.clusterPlacement = nil
            if model.clusterReview?.action == .drain { model.clusterReview = nil }
            model.clusterPlacementFailure = failure
        }
    }

    public func reviewClusterCordon(nodeUUID: UUID, cordoned: Bool, reviewOwner: UUID? = nil) {
        guard !isClusterBusy, requireClusterConnection(), let node = clusterWorker(nodeUUID), node.cordoned != cordoned else { return }
        clusterFailure = nil
        clusterReview = DesktopClusterReview(nodeUUID: nodeUUID, action: cordoned ? .cordon : .uncordon, reviewOwner: reviewOwner)
    }

    public func previewClusterDrain(nodeUUID: UUID, projectUUID: UUID, reviewOwner: UUID? = nil) {
        guard !isClusterBusy, requireClusterConnection(), clusterWorker(nodeUUID)?.cordoned == true,
              let placement = clusterPlacement, placement.projectUUID == projectUUID else { return }
        clusterReview = nil
        clusterFailure = nil
        runClusterRequest { api, cancellation in
            try api.previewClusterDrain(node: nodeUUID, project: projectUUID, cancellation: cancellation)
        } receive: { model, plan in
            guard plan.operationUUID == placement.operationUUID,
                  model.clusterPlacement?.operationUUID == plan.operationUUID else {
                model.clusterFailure = Self.clusterStateChanged()
                return
            }
            model.clusterReview = DesktopClusterReview(nodeUUID: nodeUUID, action: .drain, drain: plan, reviewOwner: reviewOwner)
        }
    }

    public func cancelClusterReview(id: UUID) {
        guard clusterReview?.id == id else { return }
        clusterReview = nil
    }

    public func confirmClusterReview(id: UUID) {
        guard !isClusterBusy, requireClusterConnection(), let review = clusterReview, review.id == id,
              let node = clusterWorker(review.nodeUUID) else { return }
        switch review.action {
        case .cordon, .uncordon:
            guard node.cordoned != (review.action == .cordon) else { return }
        case .drain:
            guard node.cordoned, let plan = review.drain, clusterPlacement?.projectUUID == plan.projectUUID,
                  clusterPlacement?.operationUUID == plan.operationUUID else { return }
        }
        clusterReview = nil
        clusterFailure = nil
        runClusterRequest(mutating: true) { api, cancellation in
            switch review.action {
            case .cordon, .uncordon:
                try api.setClusterCordoned(node: review.nodeUUID, cordoned: review.action == .cordon, cancellation: cancellation)
            case .drain:
                guard let plan = review.drain else { throw Self.clusterStateChanged() }
                try api.executeClusterDrain(node: review.nodeUUID, plan: plan, cancellation: cancellation)
            }
        } receive: { model, _ in
            model.refreshCluster(project: model.clusterSelection)
        } fail: { model, failure in
            model.clusterNodes = []
            model.clusterNextNodeName = nil
            model.clusterPlacement = nil
            model.clusterFailure = failure
        }
    }

    var clusterTaskForTesting: Task<Void, Never>? { clusterTask }

    private func clusterWorker(_ id: UUID) -> DesktopClusterNode? {
        clusterNodes.first { $0.nodeUUID == id && $0.role == "worker" && $0.condition != "Revoked" }
    }

    private func requireClusterConnection() -> Bool {
        guard case .connected = connectionState else {
            clusterFailure = DesktopControlFailure(code: "cluster.disconnected", message: "Connect to the local control daemon to inspect the cluster.")
            return false
        }
        return true
    }

    private func invalidateClusterSelection(connectionChanging: Bool = false) {
        guard connectionChanging || !clusterMutationInFlight else { return }
        cancelClusterRequest()
        clusterSelection = nil
        clusterReview = nil
        clusterNodes = []
        clusterNextNodeName = nil
        clusterPlacement = nil
        clusterFailure = nil
        clusterPlacementFailure = nil
    }

    private func cancelClusterRequest() {
        clusterCancellation?.cancel()
        clusterTask?.cancel()
        clusterRequestID = nil
        clusterCancellation = nil
        clusterTask = nil
        clusterMutationInFlight = false
        isClusterBusy = false
    }

    private func runClusterRequest<Result: Sendable>(
        mutating: Bool = false,
        _ execute: @escaping @Sendable (DesktopControlAPIClient, PersistentControlRequestCancellation) throws -> Result,
        receive: @escaping @MainActor (DesktopOperationsModel, Result) -> Void,
        fail: @escaping @MainActor (DesktopOperationsModel, DesktopControlFailure) -> Void = { $0.clusterFailure = $1 }
    ) {
        let api = self.api
        let requestID = UUID()
        let cancellation = PersistentControlRequestCancellation()
        clusterRequestID = requestID
        clusterCancellation = cancellation
        clusterMutationInFlight = mutating
        isClusterBusy = true
        clusterTask = Task { [weak self] in
            let request = Task.detached { try execute(api, cancellation) }
            defer {
                if let self, self.clusterRequestID == requestID {
                    self.clusterRequestID = nil
                    self.clusterCancellation = nil
                    self.clusterTask = nil
                    self.clusterMutationInFlight = false
                    self.isClusterBusy = false
                }
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await request.value }, onCancel: {
                    cancellation.cancel()
                    request.cancel()
                })
                guard !Task.isCancelled, let self, self.clusterRequestID == requestID else { return }
                self.clusterMutationInFlight = false
                receive(self, result)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.clusterRequestID == requestID else { return }
                fail(self, Self.failure(from: error))
            }
        }
    }

    nonisolated private static func clusterStateChanged() -> DesktopControlFailure {
        DesktopControlFailure(code: "cluster.stateChanged", message: "Cluster state changed. Refresh the cluster and review the current state.")
    }
}
