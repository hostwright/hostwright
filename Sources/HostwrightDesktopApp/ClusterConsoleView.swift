import Foundation
import HostwrightDesktopModel
import SwiftUI

struct ClusterConsoleView: View {
    @EnvironmentObject private var model: DesktopOperationsModel
    @SceneStorage("desktop.cluster.project") private var savedProject = ""
    @State private var projectQuery = ""
    @State private var reviewOwner = UUID()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Cluster")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if isConnected {
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            model.refreshCluster(project: activeProject)
                        }
                        .disabled(model.isClusterBusy)
                        .accessibilityIdentifier(DesktopAccessibilityIdentifier.clusterRefresh)
                    }
                }

                if let failure = model.clusterFailure {
                    FailureBanner(failure: failure)
                }

                if !isConnected {
                    EmptyStateView(
                        title: "Cluster unavailable",
                        message: "Connect to the local control daemon to view cluster status.",
                        accessibilityIdentifier: DesktopAccessibilityIdentifier.clusterEmpty
                    )
                } else {
                    projectSelector
                    nodeRoster
                    placementSection
                }
            }
            .padding(20)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .accessibilityIdentifier(DesktopAccessibilityIdentifier.cluster)
        .task {
            projectQuery = savedProject.isEmpty ? (model.projects.first?.name ?? "") : savedProject
            savedProject = projectQuery
            if isConnected {
                model.refreshCluster(project: activeProject)
            }
        }
        .onChange(of: model.connectionState) { _, _ in
            if isConnected {
                model.refreshCluster(project: activeProject)
            }
        }
        .onDisappear(perform: cancelOwnedReview)
        .sheet(item: Binding<DesktopClusterReview?>(
            get: {
                guard let review = ownedReview else { return nil }
                if let plan = review.drain, plan.projectUUID != drainProject { return nil }
                return review
            },
            set: { review in
                if review == nil { cancelOwnedReview() }
            }
        )) { review in
            ClusterActionReviewView(
                review: review,
                nodeName: model.clusterNodes.first { $0.nodeUUID == review.nodeUUID }?.name,
                confirm: { model.confirmClusterReview(id: review.id) },
                cancel: { model.cancelClusterReview(id: review.id) }
            )
        }
    }

    private var isConnected: Bool {
        model.connectionState == .connected
    }

    private var activeProject: String? {
        savedProject.isEmpty ? nil : savedProject
    }

    private var draftProject: String {
        projectQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var drainProject: UUID? {
        guard draftProject == savedProject else { return nil }
        return visiblePlacement?.projectUUID
    }

    private var visiblePlacement: DesktopClusterProjectPlacement? {
        guard let activeProject, let placement = model.clusterPlacement,
              placement.matches(project: activeProject) else { return nil }
        return placement
    }

    private var ownedReview: DesktopClusterReview? {
        guard let review = model.clusterReview, review.reviewOwner == reviewOwner else { return nil }
        return review
    }

    private func cancelOwnedReview() {
        if let review = ownedReview { model.cancelClusterReview(id: review.id) }
    }

    private var projectSelector: some View {
        HStack {
            TextField("Project name or UUID", text: $projectQuery)
                .accessibilityIdentifier("desktop.cluster.project")
                .onSubmit(loadProject)
            Button(draftProject.isEmpty && activeProject != nil ? "Clear placement" : "Show placement", action: loadProject)
                .disabled(model.isClusterBusy || (draftProject.isEmpty && activeProject == nil))
        }
    }

    private func drainHelp(for node: DesktopClusterNode) -> String {
        guard node.cordoned else { return "Cordon this worker before previewing a drain." }
        guard drainProject != nil else { return "Load a project’s placement to preview its drain." }
        return "Review the affected replicas and their destinations."
    }

    private var nodeRoster: some View {
        GroupBox {
            LazyVStack(alignment: .leading, spacing: 0) {
                if model.clusterNodes.isEmpty {
                    if model.isClusterBusy {
                        ProgressView("Loading cluster status")
                            .padding(12)
                    } else if model.clusterFailure == nil {
                        EmptyStateView(
                            title: "No cluster nodes",
                            message: "The control daemon reported no enrolled nodes.",
                            accessibilityIdentifier: DesktopAccessibilityIdentifier.clusterEmpty
                        )
                    }
                }

                ForEach(model.clusterNodes) { node in
                    if node.id != model.clusterNodes.first?.id { Divider() }
                    nodeRow(node)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 6)
                }

                if model.clusterNextNodeName != nil {
                    Button("Load more nodes") { model.loadMoreClusterNodes() }
                        .disabled(model.isClusterBusy)
                        .padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Nodes", systemImage: "server.rack")
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func nodeRow(_ node: DesktopClusterNode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text(node.name)
                    .font(.headline)
                Label(
                    "\(node.role.capitalized) · \(node.condition)",
                    systemImage: node.condition == "Ready" ? "checkmark.circle" : "exclamationmark.circle"
                )
                if node.cordoned {
                    Label("Cordoned", systemImage: "pause.circle")
                }
                Text(node.nodeUUID.uuidString.lowercased())
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityLabel("Node ID \(node.nodeUUID.uuidString.lowercased())")
                if node.role == "worker" {
                    Text("Capacity \(node.capacityStatus)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let heartbeat = node.lastHeartbeatAtMilliseconds {
                    LabeledContent("Last heartbeat") {
                        Text(Date(timeIntervalSince1970: Double(heartbeat) / 1_000), format: .dateTime)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)

            if node.role == "worker", node.condition != "Revoked" {
                HStack {
                    Button(node.cordoned ? "Review uncordon…" : "Review cordon…") {
                        model.reviewClusterCordon(nodeUUID: node.nodeUUID, cordoned: !node.cordoned, reviewOwner: reviewOwner)
                    }
                    .disabled(model.isClusterBusy)
                    .accessibilityLabel(node.cordoned ? "Review uncordon for \(node.name)" : "Review cordon for \(node.name)")
                    .accessibilityIdentifier("desktop.cluster.cordon.\(node.nodeUUID.uuidString.lowercased())")

                    Button("Preview drain…") {
                        guard let project = drainProject else { return }
                        model.previewClusterDrain(nodeUUID: node.nodeUUID, projectUUID: project, reviewOwner: reviewOwner)
                    }
                    .disabled(model.isClusterBusy || !node.cordoned || drainProject == nil)
                    .help(drainHelp(for: node))
                    .accessibilityLabel("Preview drain for \(node.name)")
                    .accessibilityIdentifier("desktop.cluster.drain.\(node.nodeUUID.uuidString.lowercased())")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var placementSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if activeProject == model.clusterSelection, let failure = model.clusterPlacementFailure {
                    FailureBanner(failure: failure)
                } else if let placement = visiblePlacement {
                    placementRows(placement)
                } else if model.isClusterBusy, let activeProject, model.clusterSelection == activeProject {
                    ProgressView("Loading project placement")
                } else {
                    Text(activeProject == nil
                         ? "Choose a project to view its replica assignments and preview a drain."
                         : "Refresh to load this project’s current placement.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Label("Project placement", systemImage: "square.stack.3d.up")
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func loadProject() {
        guard isConnected, !model.isClusterBusy, !draftProject.isEmpty || activeProject != nil else { return }
        savedProject = draftProject
        model.refreshCluster(project: activeProject)
    }

    private func placementRows(_ placement: DesktopClusterProjectPlacement) -> some View {
        let names = Dictionary(uniqueKeysWithValues: model.clusterNodes.map { ($0.nodeUUID, $0.name) })
        return LazyVStack(alignment: .leading, spacing: 8) {
            Text(placement.projectName)
                .font(.headline)
            if placement.replicas.isEmpty {
                Text("No replica assignments were reported.")
                    .foregroundStyle(.secondary)
            }
            ForEach(placement.replicas) { replica in
                let worker = names[replica.nodeUUID] ?? replica.nodeUUID.uuidString.lowercased()
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(replica.service) · replica \(replica.index)")
                        .font(.subheadline.weight(.semibold))
                    Text("\(worker) · generation \(replica.assignmentGeneration)")
                    Text("Assignment: \(replica.assignmentOutcome)")
                    if let observation = replica.observation {
                        Text("Lifecycle: \(observation.lifecycle)")
                        if replica.observationStatus == "last-known" {
                            LabeledContent("Last known") {
                                Text(Date(timeIntervalSince1970: Double(observation.observedAtMilliseconds) / 1_000), format: .dateTime)
                            }
                        }
                        Text("Health: \(observation.health)")
                    } else {
                        Text("Runtime observation \(replica.observationStatus.replacingOccurrences(of: "-", with: " "))")
                    }
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
            if placement.nextReplicaOffset != nil {
                Button("Load more replicas") { model.loadMoreClusterPlacements() }
                    .disabled(model.isClusterBusy)
            }
        }
    }
}

struct ClusterActionReviewView: View {
    let review: DesktopClusterReview
    let nodeName: String?
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 4) {
                if let nodeName { Text(nodeName).font(.headline) }
                Text("Worker \(review.nodeUUID.uuidString.lowercased())")
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                Text(explanation)
                    .foregroundStyle(.secondary)
            }
            if let drain = review.drain {
                drainDetails(drain)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("desktop.cluster.review.cancel")
                Button(title, role: review.action == .drain ? .destructive : nil, action: confirm)
                    .accessibilityIdentifier("desktop.cluster.review.confirm")
            }
        }
        .padding(20)
        .frame(minWidth: 360, idealWidth: 480)
        .accessibilityIdentifier("desktop.cluster.review")
    }

    private var title: String {
        switch review.action {
        case .cordon: return "Cordon worker"
        case .uncordon: return "Uncordon worker"
        case .drain: return "Drain worker"
        }
    }

    private var explanation: String {
        switch review.action {
        case .cordon:
            return "Prevent new placements on this worker. Existing workloads keep running."
        case .uncordon:
            return "Allow this worker to receive new placements when it is eligible."
        case .drain:
            return "Stop this project’s affected replicas on the source worker before starting their replacements."
        }
    }

    private func drainDetails(_ drain: DesktopClusterDrainPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Project \(drain.projectUUID.uuidString.lowercased())")
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(drain.moves.enumerated()), id: \.offset) { _, move in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(move.serviceName) · replica \(move.replicaIndex)")
                                .font(.subheadline.weight(.semibold))
                            Text("Destination \(move.nodeUUID.uuidString.lowercased())")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            Text("Plan \(drain.confirmationSHA256)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .font(.callout)
    }
}
