import Foundation
import SwiftUI
import HostwrightDesktopModel
import UniformTypeIdentifiers

public struct MenuBarLabel: View {
    @EnvironmentObject private var model: DesktopOperationsModel

    public init() {}

    public var body: some View {
        Label(model.connectionState.label, systemImage: connectionImage)
            .foregroundStyle(connectionColor)
            .accessibilityLabel("Hostwright connection: \(model.connectionState.label)")
    }

    private var connectionImage: String {
        switch model.connectionState {
        case .connected: return "checkmark.circle.fill"
        case .connecting, .reconnecting: return "arrow.triangle.2.circlepath"
        case .unavailable: return "exclamationmark.triangle.fill"
        case .disconnected: return "circle"
        }
    }

    private var connectionColor: Color {
        switch model.connectionState {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .unavailable: return .red
        case .disconnected: return .secondary
        }
    }
}

public struct OperationsConsoleView: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SceneStorage(DesktopSceneStorageKey.selection) private var storedSelection = "overview"
    @SceneStorage(DesktopSceneStorageKey.selectedProject) private var storedProjectID = ""
    @SceneStorage(DesktopSceneStorageKey.selectedService) private var storedServiceID = ""
    @State private var isManifestImporterPresented = false
    @State private var manifestImporterError: String?

    public init(initialSelection: String? = nil) {
        _storedSelection = SceneStorage(
            wrappedValue: initialSelection ?? "overview",
            DesktopSceneStorageKey.selection
        )
    }

    public var body: some View {
        NavigationSplitView {
            List(selection: $storedSelection) {
                Section("Workspace") {
                    Label("Overview", systemImage: "rectangle.3.group")
                        .accessibilityLabel("Workspace: Overview")
                        .accessibilityIdentifier(DesktopAccessibilityIdentifier.workspaceOverview)
                        .tag("overview")
                    Label("Cluster", systemImage: "server.rack")
                        .accessibilityLabel("Workspace: Cluster")
                        .accessibilityIdentifier(DesktopAccessibilityIdentifier.workspaceCluster)
                        .tag("cluster")
                    Label("Events", systemImage: "list.bullet.rectangle")
                        .accessibilityLabel("Workspace: Events")
                        .accessibilityIdentifier(DesktopAccessibilityIdentifier.workspaceEvents)
                        .tag("events")
                    Label("Logs", systemImage: "text.alignleft")
                        .accessibilityLabel("Workspace: Logs")
                        .accessibilityIdentifier(DesktopAccessibilityIdentifier.workspaceLogs)
                        .tag("logs")
                }

                Section("Connection") {
                    Label(model.connectionState.label, systemImage: connectionImage)
                        .foregroundStyle(connectionColor)
                        .accessibilityLabel("Connection: \(model.connectionState.label)")
                        .accessibilityIdentifier(DesktopAccessibilityIdentifier.connectionState)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("Hostwright")
        } detail: {
            Group {
                switch storedSelection {
                case "cluster": ClusterConsoleView()
                case "events": EventsView()
                case "logs": LogsView(selectedServiceID: selectedServiceBinding)
                default: OverviewView(
                    selectedProjectID: selectedProjectBinding,
                    selectedServiceID: selectedServiceBinding,
                    openLogs: { storedSelection = "logs" }
                )
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        isManifestImporterPresented = true
                    } label: {
                        Label("Choose manifest", systemImage: "doc.badge.plus")
                    }
                    .accessibilityIdentifier(DesktopAccessibilityIdentifier.manifestSelect)

                    Button {
                        model.reconnect()
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                    }
                    .accessibilityIdentifier(DesktopAccessibilityIdentifier.reconnect)

                    Button {
                        model.disconnect()
                    } label: {
                        Label("Disconnect", systemImage: "xmark.circle")
                    }
                    .disabled(
                        model.actionAvailability(
                            for: DesktopAccessibilityIdentifier.disconnect
                        ).state != .available
                    )
                    .accessibilityIdentifier(DesktopAccessibilityIdentifier.disconnect)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: storedSelection)
        .task {
            updateSelectionValidity(for: model.projects)
            if case .disconnected = model.connectionState {
                model.connect()
            }
        }
        .onChange(of: model.projects) { _, projects in
            updateSelectionValidity(for: projects)
        }
        .onChange(of: model.connectionState) { _, _ in
            updateSelectionValidity(for: model.projects)
        }
        .fileImporter(
            isPresented: $isManifestImporterPresented,
            allowedContentTypes: [
                UTType(filenameExtension: "yaml") ?? .plainText,
                UTType(filenameExtension: "yml") ?? .plainText,
            ],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else {
                    manifestImporterError = "Choose one Hostwright manifest to continue."
                    return
                }
                model.selectManifest(at: url.standardizedFileURL.path)
            case .failure(let error):
                guard (error as NSError).code != NSUserCancelledError else { return }
                manifestImporterError = "The manifest could not be opened. Try selecting it again."
            }
        }
        .alert(
            "Manifest Selection Failed",
            isPresented: Binding(
                get: { manifestImporterError != nil },
                set: { if !$0 { manifestImporterError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(manifestImporterError ?? "The selected manifest could not be opened.")
        }
    }

    private var selectedProjectBinding: Binding<String?> {
        Binding(
            get: { storedProjectID.isEmpty ? nil : storedProjectID },
            set: { storedProjectID = $0 ?? "" }
        )
    }

    private var selectedServiceBinding: Binding<String?> {
        Binding(
            get: { storedServiceID.isEmpty ? nil : storedServiceID },
            set: {
                if storedServiceID != ($0 ?? "") {
                    model.cancelLogStream(clearBuffer: true)
                }
                storedServiceID = $0 ?? ""
            }
        )
    }

    private func updateSelectionValidity(for projects: [DesktopProjectStatus]) {
        if projects.isEmpty {
            if case .unavailable = model.connectionState {
                storedProjectID = ""
                storedServiceID = ""
            }
            return
        }

        if !storedProjectID.isEmpty, !projects.contains(where: { $0.id == storedProjectID }) {
            storedProjectID = ""
        }

        guard let project = projects.first else {
            storedServiceID = ""
            return
        }
        if !storedServiceID.isEmpty, !project.services.contains(where: { $0.id == storedServiceID }) {
            storedServiceID = ""
        }
    }

    private var connectionImage: String {
        switch model.connectionState {
        case .connected: return "checkmark.circle.fill"
        case .connecting, .reconnecting: return "arrow.triangle.2.circlepath"
        case .unavailable: return "exclamationmark.triangle.fill"
        case .disconnected: return "circle"
        }
    }

    private var connectionColor: Color {
        switch model.connectionState {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .unavailable: return .red
        case .disconnected: return .secondary
        }
    }
}

private struct OverviewView: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    @Binding var selectedProjectID: String?
    @Binding var selectedServiceID: String?
    let openLogs: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Operations overview")
                        .font(.title2.weight(.semibold))
                    Text(model.daemonHealth?.statusLabel ?? "Health has not been observed")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh status", systemImage: "arrow.clockwise") {
                    model.refreshStatus()
                }
                .disabled(
                    model.actionAvailability(
                        for: DesktopAccessibilityIdentifier.statusRefresh
                    ).state != .available
                )
                .accessibilityIdentifier(DesktopAccessibilityIdentifier.statusRefresh)
            }
            .padding(.horizontal)

            if let project = model.projects.first {
                LifecycleCommandBar(project: project)
                    .padding(.horizontal)
            }

            if let failure = model.lastFailure {
                FailureBanner(failure: failure)
            }

            if DesktopCollectionState(count: model.projects.count) == .populated {
                Table(model.projects, selection: $selectedProjectID) {
                    TableColumn("Project") { project in
                        Label(project.name, systemImage: project.availability.systemImage)
                            .foregroundStyle(projectColor(project.availability))
                            .accessibilityLabel("Project \(project.name), \(project.availability.label)")
                    }
                    TableColumn("Manifest") { project in
                        Text(project.manifestPath)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    TableColumn("Services") { project in
                        Text("\(project.services.count)")
                            .monospacedDigit()
                    }
                    TableColumn("Status") { project in
                        Text(project.availability.label)
                            .foregroundStyle(projectColor(project.availability))
                    }
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .frame(minHeight: 120)
            }

            if let project = model.projects.first {
                ServiceTable(project: project, selectedServiceID: $selectedServiceID, openLogs: openLogs)
            } else {
                EmptyStateView(
                    title: "No project status yet",
                    message: "Connect to the local daemon to observe its configured project.",
                    accessibilityIdentifier: DesktopAccessibilityIdentifier.emptyOverview
                )
            }
        }
        .padding(.vertical)
        .navigationTitle("Overview")
        .accessibilityIdentifier(DesktopAccessibilityIdentifier.overview)
        .sheet(item: lifecycleReviewBinding) { plan in
            LifecycleReviewView(plan: plan)
                .environmentObject(model)
        }
    }

    private var lifecycleReviewBinding: Binding<DesktopLifecyclePlanReview?> {
        Binding(
            get: { model.lifecycleState.reviewPlan },
            set: { if $0 == nil { model.cancelLifecycle() } }
        )
    }
}

private struct LifecycleCommandBar: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    let project: DesktopProjectStatus

    var body: some View {
        HStack(spacing: 8) {
            ForEach(DesktopLifecycleAction.allCases, id: \.rawValue) { action in
                Button(action.label, systemImage: action.systemImage) {
                    model.previewLifecycle(action, manifestPath: project.manifestPath)
                }
                .disabled(
                    model.actionAvailability(
                        for: identifier(for: action),
                        context: DesktopActionAvailabilityContext(projectID: project.id)
                    ).state != .available
                )
                .accessibilityIdentifier(identifier(for: action))
                .help("Review the exact \(action.rawValue) plan for \(project.name)")
            }
            Spacer()
            lifecycleStatus
                .font(.caption)
                .foregroundStyle(.secondary)
            if case .previewing = model.lifecycleState {
                Button("Cancel", role: .cancel) { model.cancelLifecycle() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Cancel lifecycle preview")
                    .accessibilityIdentifier(DesktopAccessibilityIdentifier.lifecycleCancel)
            }
        }
        .controlSize(.regular)
    }

    @ViewBuilder
    private var lifecycleStatus: some View {
        switch model.lifecycleState {
        case .idle:
            EmptyView()
        case .previewing(let action):
            Label("Reviewing \(action.rawValue)…", systemImage: "hourglass")
        case .awaitingConfirmation(let plan):
            Label("\(plan.action.label) ready for review", systemImage: "checkmark.circle")
        case .executing(let plan):
            Label("Running \(plan.action.rawValue)…", systemImage: "progress.indicator")
        case .succeeded(let result):
            Label("\(result.action.label) completed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .cancelled(let action):
            Label("\(action.label) cancelled", systemImage: "xmark.circle")
        }
    }

    private func identifier(for action: DesktopLifecycleAction) -> String {
        switch action {
        case .up: DesktopAccessibilityIdentifier.lifecycleUp
        case .down: DesktopAccessibilityIdentifier.lifecycleDown
        case .restart: DesktopAccessibilityIdentifier.lifecycleRestart
        }
    }
}

private struct LifecycleReviewView: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    let plan: DesktopLifecyclePlanReview

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Review \(plan.action.rawValue) plan")
                        .font(.title2.weight(.semibold))
                    Text(plan.projectName)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(plan.nodes.count) change\(plan.nodes.count == 1 ? "" : "s")")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                reviewRow("Manifest", plan.manifestPath)
                reviewRow("Manifest SHA-256", plan.manifestSHA256)
                reviewRow("Observation SHA-256", plan.observationSHA256)
                reviewRow("Plan SHA-256", plan.planSHA256)
            }
            .textSelection(.enabled)

            Table(plan.nodes) {
                TableColumn("Action") { node in Text(node.action) }
                TableColumn("Service") { node in Text(node.serviceName) }
                TableColumn("Resource") { node in
                    Text(node.resourceIdentifier)
                        .font(.system(.body, design: .monospaced))
                        .lineLimit(1)
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .frame(minHeight: 180)

            HStack {
                Button("Cancel", role: .cancel) {
                    model.cancelLifecycle()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(DesktopAccessibilityIdentifier.lifecycleCancel)
                Spacer()
                if model.lifecycleState.isExecuting {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Lifecycle action in progress")
                }
                Button("Confirm \(plan.action.label)") {
                    model.confirmLifecycle(planSHA256: plan.planSHA256)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    model.actionAvailability(
                        for: DesktopAccessibilityIdentifier.lifecycleConfirm
                    ).state != .available
                )
                .accessibilityIdentifier(DesktopAccessibilityIdentifier.lifecycleConfirm)
            }
        }
        .padding(20)
        .frame(minWidth: 480, idealWidth: 760, minHeight: 430)
        .accessibilityIdentifier(DesktopAccessibilityIdentifier.lifecycleReview)
    }

    private func reviewRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ServiceTable: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    let project: DesktopProjectStatus
    @Binding var selectedServiceID: String?
    let openLogs: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Services")
                .font(.headline)
                .padding(.horizontal)
            if DesktopCollectionState(count: project.services.count) == .populated {
                Table(project.services, selection: $selectedServiceID) {
                    TableColumn("Service") { service in
                        Label(service.id, systemImage: service.availability.systemImage)
                            .foregroundStyle(projectColor(service.availability))
                            .accessibilityLabel("Service \(service.id), \(service.detailLabel)")
                    }
                    TableColumn("Lifecycle") { service in
                        Text(service.detailLabel)
                            .foregroundStyle(.secondary)
                    }
                    TableColumn("Resource") { service in
                        Text(service.resourceIdentifier ?? "Not observed")
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(1)
                    }
                    TableColumn("Logs") { service in
                        Button("Open", systemImage: "text.alignleft") {
                            selectedServiceID = service.id
                            model.openLogStream(for: service.id)
                            openLogs()
                        }
                        .labelStyle(.iconOnly)
                        .help("Open finite logs for \(service.id)")
                        .accessibilityLabel("Open logs for \(service.id)")
                        .disabled(
                            model.actionAvailability(
                                for: DesktopAccessibilityIdentifier.selectedLogsOpen,
                                context: DesktopActionAvailabilityContext(
                                    projectID: project.id,
                                    serviceID: service.id
                                )
                            ).state != .available
                        )
                        .accessibilityIdentifier(
                            DesktopAccessibilityIdentifier.logsOpen(for: service.id)
                        )
                    }
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .frame(minHeight: 120)
            } else {
                EmptyStateView(
                    title: "No service status yet",
                    message: "The daemon has not reported any configured services.",
                    accessibilityIdentifier: DesktopAccessibilityIdentifier.emptyServices
                )
            }
        }
    }
}

private struct EventsView: View {
    @EnvironmentObject private var model: DesktopOperationsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Events")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    model.startEventStream()
                }
                .disabled(
                    model.actionAvailability(
                        for: DesktopAccessibilityIdentifier.eventsRefresh
                    ).state != .available
                )
                .accessibilityIdentifier(DesktopAccessibilityIdentifier.eventsRefresh)
                if model.isEventStreamRunning {
                    Button("Cancel", systemImage: "xmark") {
                        model.cancelEventStream()
                    }
                    .accessibilityIdentifier(DesktopAccessibilityIdentifier.eventsCancel)
                }
            }
            .padding()
            if let failure = model.lastFailure {
                FailureBanner(failure: failure)
                    .padding(.bottom, 8)
            }
            Divider()
            if model.events.isEmpty {
                EmptyStateView(
                    title: "No events loaded",
                    message: "Refresh to read the daemon's bounded local event snapshot.",
                    accessibilityIdentifier: DesktopAccessibilityIdentifier.emptyEvents
                )
            } else {
                List(model.events) { event in
                    EventRow(event: event)
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("Events")
        .accessibilityIdentifier(DesktopAccessibilityIdentifier.events)
    }
}

private struct EventRow: View {
    let event: DesktopEvent

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: eventImage)
                .foregroundStyle(eventColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(event.type)
                        .font(.headline)
                    Text(event.timestamp)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(event.message)
                Text(event.serviceName ?? event.projectID ?? event.source)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(event.severity.capitalized)
                .font(.caption.weight(.medium))
                .foregroundStyle(eventColor)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(event.severity) event \(event.type): \(event.message)")
    }

    private var eventImage: String {
        switch event.severity {
        case "error": return "xmark.octagon.fill"
        case "warning": return "exclamationmark.triangle.fill"
        default: return "info.circle.fill"
        }
    }

    private var eventColor: Color {
        switch event.severity {
        case "error": return .red
        case "warning": return .orange
        default: return .secondary
        }
    }
}

private struct LogsView: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    @Binding var selectedServiceID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Logs")
                    .font(.title2.weight(.semibold))
                Spacer()
                if let selectedServiceID {
                    Button("Open", systemImage: "text.alignleft") {
                        model.openLogStream(for: selectedServiceID)
                    }
                    .disabled(
                        model.actionAvailability(
                            for: DesktopAccessibilityIdentifier.selectedLogsOpen,
                            context: DesktopActionAvailabilityContext(
                                serviceID: selectedServiceID
                            )
                        ).state != .available
                    )
                    .accessibilityIdentifier(DesktopAccessibilityIdentifier.selectedLogsOpen)
                }
                if model.isLogStreamRunning {
                    Button("Cancel", systemImage: "xmark") {
                        model.cancelLogStream()
                    }
                    .accessibilityIdentifier(DesktopAccessibilityIdentifier.logsCancel)
                }
            }
            .padding()
            if let failure = model.lastFailure {
                FailureBanner(failure: failure)
                    .padding(.bottom, 8)
            }
            Divider()
            if model.logChunks.isEmpty {
                EmptyStateView(
                    title: "No logs loaded",
                    message: "Select a service with an observed resource to read its bounded logs.",
                    accessibilityIdentifier: DesktopAccessibilityIdentifier.emptyLogs
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.logChunks) { chunk in
                            Text(chunk.text)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 2)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .background(.quaternary.opacity(0.35))
            }
        }
        .navigationTitle("Logs")
        .accessibilityIdentifier(DesktopAccessibilityIdentifier.logs)
    }
}

public struct MenuBarHealthView: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    @Environment(\.openWindow) private var openWindow

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.connectionState.label, systemImage: connectionImage)
                .accessibilityLabel("Hostwright connection: \(model.connectionState.label)")
                .accessibilityIdentifier(DesktopAccessibilityIdentifier.menuConnectionState)
            if let health = model.daemonHealth {
                Text("Daemon: \(health.statusLabel)")
                    .font(.caption)
            }
            Divider()
            Button("Reconnect", systemImage: "arrow.clockwise") {
                model.reconnect()
            }
            .accessibilityIdentifier(DesktopAccessibilityIdentifier.menuReconnect)
            Button("Open Hostwright", systemImage: "macwindow") {
                openWindow(id: "operations")
                NSApp.activate(ignoringOtherApps: true)
            }
            .accessibilityIdentifier(DesktopAccessibilityIdentifier.menuOpenWindow)
            Button("Quit Hostwright", systemImage: "power") {
                NSApplication.shared.terminate(nil)
            }
            .accessibilityIdentifier(DesktopAccessibilityIdentifier.menuQuit)
        }
        .padding(8)
    }

    private var connectionImage: String {
        switch model.connectionState {
        case .connected: return "checkmark.circle.fill"
        case .connecting, .reconnecting: return "arrow.triangle.2.circlepath"
        case .unavailable: return "exclamationmark.triangle.fill"
        case .disconnected: return "circle"
        }
    }
}

struct FailureBanner: View {
    let failure: DesktopControlFailure

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Control request unavailable")
                    .font(.headline)
                Text(failure.message)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Control request unavailable: \(failure.message)")
    }
}

struct EmptyStateView: View {
    let title: String
    let message: String
    let accessibilityIdentifier: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "shippingbox")
                .font(.title)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(message)")
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private func projectColor(_ availability: DesktopServiceAvailability) -> Color {
    switch availability {
    case .healthy: return .green
    case .transitional: return .orange
    case .failed: return .red
    case .absent, .unknown: return .secondary
    }
}
