import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

struct DaemonClusterWorkerLifecycleDispatch: Sendable {
    enum DispatchError: Error, Equatable {
        case controlUnavailable
        case invalidOffers
        case workerUnavailable(UUID)
    }

    struct Preview: Sendable {
        let commitment: ClusterPlanCommitment
        let authority: ClusterWorkerRemovalAuthority
        fileprivate let requests: [ClusterWorkerPlanSliceRequest]
        fileprivate let gates: [UUID: [ClusterLifecycleDependencyGate]]
        fileprivate let externallyVerified: Set<UUID>
        fileprivate let pinnedWorkerLeaves: [UUID: String]

        var delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]? {
            let bundles = Dictionary(uniqueKeysWithValues: requests.compactMap { request in
                request.imageTrust.map { (request.targetNodeUUID.uuidString.lowercased(), $0) }
            })
            return bundles.isEmpty ? nil : bundles
        }
    }

    struct Outcome: Sendable, Equatable {
        let nodeUUID: UUID
        let result: ClusterWorkerExecuteSliceResult?
        let latencyMilliseconds: UInt64?
    }

    struct ControlCallbacks: Sendable {
        let collect: @Sendable ([ClusterDependencyTarget], ClusterAssignmentBinding, UUID) async throws -> [ClusterDependencyFact]
        let execute: @Sendable (ClusterWorkerPlanSliceRequest, ClusterAssignmentBinding, ClusterControlDependencyEvidence) async throws -> ClusterWorkerExecuteSliceResult
    }

    let repository: ClusterWorkerRemovalRepository
    let links: DaemonClusterControlLinks
    private let imageTrustStore: SQLiteStateStore?
    let auditRecorder: (any ControlSecurityAuditRecording)?
    let secretDelivery: DaemonClusterSecretDelivery?

    init(
        repository: ClusterWorkerRemovalRepository, links: DaemonClusterControlLinks,
        imageTrustStore: SQLiteStateStore? = nil,
        auditRecorder: (any ControlSecurityAuditRecording)? = nil, secretDelivery: DaemonClusterSecretDelivery? = nil
    ) {
        self.repository = repository
        self.links = links
        self.imageTrustStore = imageTrustStore
        self.auditRecorder = auditRecorder
        self.secretDelivery = secretDelivery
    }

    func preview(
        offers: [UUID: ClusterAssignmentOffer], operationUUID: UUID,
        command: ClusterWorkerPlanSliceRequest.Command, timeoutSeconds: Int, parallelism: Int,
        subject: String? = nil, runtimeProvider: RuntimeProviderSelection? = nil,
        planControl: ((ClusterWorkerPlanSliceRequest, ClusterWorkerRemovalAuthority) throws -> LifecyclePlan)? = nil
    ) async throws -> Preview {
        guard let authority = try repository.controlAuthority() else { throw DispatchError.controlUnavailable }
        let (requests, graph, manifest) = try prepare(
            offers: offers, operationUUID: operationUUID, command: command,
            timeoutSeconds: timeoutSeconds, parallelism: parallelism, authority: authority, includesControl: planControl != nil,
            runtimeProvider: runtimeProvider
        )
        if command == .up {
            do {
                try ClusterGatewayPlacementValidation.requireUniquePorts(manifest: manifest, graph: graph)
            } catch let refusal as ClusterGatewayPlacementValidation.Refusal {
                throw HostwrightDiagnostic(code: .daemonConflict, message: refusal.description)
            }
        }
        var nodePlans: [ClusterNodePlanReference] = []
        for request in requests {
            if request.targetNodeUUID == authority.controlNodeUUID {
                guard let planControl, let offer = request.offer else { throw DispatchError.invalidOffers }
                let local: LifecyclePlan
                do {
                    local = try planControl(request, authority)
                } catch RuntimeProviderSelectionError.providerUnavailable, RuntimeProviderSelectionError.noCompatibleProvider {
                    throw ClusterWorkerPlanRefusal(nodeUUID: request.targetNodeUUID, reason: .providerUnavailable)
                }
                let gates = try graph.lifecycleGates(for: request.targetNodeUUID, projectUUID: offer.projectUUID,
                    generations: request.assignmentGenerations, direction: .start)
                let expectedScope = ClusterLifecyclePlanScope(
                    nodeUUID: request.targetNodeUUID, assignmentGeneration: offer.generation, placementMapSHA256: offer.inputs.placementMapSHA256,
                    fencingToken: offer.fencingToken, operationUUID: operationUUID, remoteGates: gates
                )
                guard local.clusterScope == expectedScope, local.manifestSHA256 == offer.inputs.manifestSHA256,
                      local.projectResourceUUID == offer.projectUUID.uuidString.lowercased(), local.command == .up,
                      local.parallelism == parallelism else { throw DispatchError.invalidOffers }
                guard try repository.controlAuthority() == authority else { throw DispatchError.controlUnavailable }
                nodePlans.append(try ClusterNodePlanReference(
                    nodeUUID: request.targetNodeUUID, assignmentGeneration: offer.generation, nodePlanSHA256: local.planSHA256
                ))
                continue
            }
            let link = try currentLink(node: request.targetNodeUUID, authority: authority)
            let hash = try await planRemoteSlice(request, on: link, authority: authority, subject: subject, timeout: request.planningTimeout)
            guard try currentLink(node: request.targetNodeUUID, authority: authority).id == link.id else {
                throw DispatchError.workerUnavailable(request.targetNodeUUID)
            }
            nodePlans.append(try ClusterNodePlanReference(
                nodeUUID: request.targetNodeUUID, assignmentGeneration: request.assignmentGenerations[request.targetNodeUUID] ?? 0,
                nodePlanSHA256: hash
            ))
        }
        let remoteEdges = graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }
        let commitment = try ClusterPlanCommitment(nodePlans: nodePlans, crossNodeDependencyEdges: Array(remoteEdges))
        return try buildPreview(commitment: commitment, authority: authority, requests: requests, graph: graph)
    }

    func planRemoteSlice(
        _ request: ClusterWorkerPlanSliceRequest, on link: DaemonClusterControlLinks.Link,
        authority: ClusterWorkerRemovalAuthority, subject: String?, timeout: Duration,
        authorize: @escaping @Sendable () throws -> Void = {}
    ) async throws -> String {
        try await link.session.planSlice(request, timeout: timeout, recorder: auditRecorder, subject: subject) {
            try authorize()
            guard try currentLink(node: request.targetNodeUUID, authority: authority).id == link.id else {
                throw DispatchError.workerUnavailable(request.targetNodeUUID)
            }
        }
    }

    func requireSecretPolicies(_ preview: Preview, permitsSecretDelivery: Bool) throws {
        for request in preview.requests where request.targetNodeUUID != preview.authority.controlNodeUUID {
            guard let target = try DaemonClusterSecretDelivery.target(for: request) else { continue }
            guard permitsSecretDelivery, let secretDelivery else {
                throw HostwrightDiagnostic(code: .secretDenied, message: "Secret delivery requires an authorized confirmed assignment.")
            }
            do {
                try secretDelivery.requirePolicy(target)
            } catch {
                throw HostwrightDiagnostic(code: .secretDenied, message: "A planned worker is no longer authorized to receive this project's secrets.")
            }
        }
    }

    func executeRemoteSlice(
        _ request: ClusterWorkerPlanSliceRequest, on link: DaemonClusterControlLinks.Link, confirmation: String,
        timeout: Duration, subject: String?, authorizeReply: (@Sendable () throws -> Void)? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult {
        try await link.session.executeSlice(request, confirmation: confirmation, timeout: timeout,
            recorder: auditRecorder, subject: subject, authorizeReply: authorizeReply, authorize: authorize)
    }

    func execute(
        _ preview: Preview, confirmation: String, completed: Set<UUID> = [], waiting: [UUID: UUID] = [:],
        subject: String? = nil, permitsSecretDelivery: Bool = false,
        requireAuthorization: @escaping @Sendable () throws -> Void = {},
        requireReceiptAuthorization: (@Sendable () throws -> Void)? = nil,
        control: ControlCallbacks? = nil,
        record: (Outcome) throws -> Void = { _ in }
    ) async throws -> [Outcome] {
        try preview.commitment.requireConfirmation(confirmation)
        try requireCurrent(preview)
        let requests = Dictionary(uniqueKeysWithValues: preview.requests.map { ($0.targetNodeUUID, $0) })
        let references = Dictionary(uniqueKeysWithValues: preview.commitment.nodePlans.map { ($0.nodeUUID, $0) })
        let bindings = try requests.mapValues { request in
            guard let reference = references[request.targetNodeUUID], let offer = request.offer else {
                throw DispatchError.invalidOffers
            }
            return try offer.confirmed(nodePlanSHA256: reference.nodePlanSHA256)
        }
        let nodes = preview.commitment.nodePlans.map(\.nodeUUID)
        guard preview.externallyVerified.isSubset(of: completed), completed.isSubset(of: Set(nodes)), completed.isDisjoint(with: waiting.keys),
              waiting.allSatisfy({ node, placement in
                  preview.gates[node]?.contains(where: { $0.waitingPlacementID == placement }) == true
              }) else { throw DispatchError.invalidOffers }

        let authorizeReceipt = requireReceiptAuthorization ?? requireAuthorization
        var outcomes: [UUID: Outcome] = [:]
        func save(_ result: ClusterWorkerExecuteSliceResult?, node: UUID, latencyMilliseconds: UInt64? = nil) throws {
            try (result == nil ? requireAuthorization : authorizeReceipt)()
            let outcome = Outcome(nodeUUID: node, result: result, latencyMilliseconds: latencyMilliseconds)
            try record(outcome)
            outcomes[node] = outcome
        }

        for request in preview.requests {
            let node = request.targetNodeUUID
            guard let binding = bindings[node] else { throw DispatchError.invalidOffers }
            try Task.checkCancellation()
            try requireCurrent(preview)
            try requireAuthorization()
            if completed.contains(node) {
                try save(.init(status: .alreadySucceeded, operationUUID: request.operationUUID, nodePlanSHA256: binding.nodePlanSHA256), node: node)
            } else if let placement = waiting[node] {
                try save(.init(status: .interrupted, operationUUID: request.operationUUID, nodePlanSHA256: binding.nodePlanSHA256,
                               waitingPlacementID: placement), node: node)
            } else if node == preview.authority.controlNodeUUID {
                _ = try await executeControl(request, binding: binding, preview: preview, control: control,
                    evidence: .init(facts: [], validateSources: requireAuthorization)) {
                    try save($0, node: node, latencyMilliseconds: $1)
                }
            } else {
                let result = try await executeSlice(request, binding: binding, preview: preview, subject: subject,
                    permitsSecretDelivery: permitsSecretDelivery, deliverSecrets: true,
                    requireAuthorization: requireAuthorization, authorizeReceipt: authorizeReceipt) {
                    try save($0, node: node, latencyMilliseconds: $1)
                }
                if result == nil { try save(nil, node: node) }
            }
        }

        var revisited: [UUID: Set<UUID>] = [:]
        var advanced = true
        while advanced {
            advanced = false
            for node in nodes {
                guard let placement = outcomes[node]?.result?.waitingPlacementID,
                      let request = requests[node], let binding = bindings[node],
                      revisited[node]?.contains(placement) != true else { continue }
                let onControl = node == preview.authority.controlNodeUUID
                if !onControl, waiting[node] == placement {
                    try requireAuthorization()
                    guard try await workerRetainsWait(request, binding: binding, preview: preview,
                        subject: subject, requireAuthorization: requireAuthorization) else { continue }
                }
                let gates = preview.gates[node, default: []].filter { $0.waitingPlacementID == placement }
                guard let evidence = try await gather(gates, operation: request.operationUUID, bindings: bindings,
                    preview: preview, control: control, requireAuthorization: requireAuthorization) else { continue }
                try requireAuthorization()
                if onControl {
                    guard try evidence.satisfies(gates, operation: request.operationUUID) else { continue }
                    revisited[node, default: []].insert(placement)
                    let localEvidence = try evidence.controlEvidence(dispatch: self, authority: preview.authority, authorize: requireAuthorization)
                    if let result = try await executeControl(request, binding: binding, preview: preview, control: control,
                        evidence: localEvidence, record: { try save($0, node: node, latencyMilliseconds: $1) }) {
                        advanced = advanced || result.waitingPlacementID != placement
                    }
                } else if let participants = try await forward(evidence, to: request, binding: binding,
                    preview: preview, requireAuthorization: requireAuthorization), try evidence.satisfies(gates, operation: request.operationUUID) {
                    revisited[node, default: []].insert(placement)
                    if let result = try await executeSlice(request, binding: binding, preview: preview, participants: participants,
                        subject: subject, permitsSecretDelivery: permitsSecretDelivery, deliverSecrets: false,
                        requireAuthorization: requireAuthorization, authorizeReceipt: authorizeReceipt,
                        record: { try save($0, node: node, latencyMilliseconds: $1) }) {
                        advanced = advanced || result.waitingPlacementID != placement
                    }
                }
            }
        }
        return nodes.compactMap { outcomes[$0] }
    }

    private func executeControl(
        _ request: ClusterWorkerPlanSliceRequest, binding: ClusterAssignmentBinding, preview: Preview, control: ControlCallbacks?,
        evidence: ClusterControlDependencyEvidence, record: (ClusterWorkerExecuteSliceResult, UInt64?) throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult? {
        guard let control else { throw DispatchError.invalidOffers }
        let startedAt = ContinuousClock.now
        let result: ClusterWorkerExecuteSliceResult
        do {
            result = try await control.execute(request, binding, evidence)
        } catch is CancellationError {
            throw CancellationError()
        } catch ClusterDependencyFactError.staleObservation, ClusterDependencyFactError.unauthorizedSource {
            try requireCurrent(preview)
            return nil
        }
        guard result.operationUUID == request.operationUUID, result.nodePlanSHA256 == binding.nodePlanSHA256,
              result.waitingPlacementID.map({ placement in preview.gates[request.targetNodeUUID]?.contains {
                  $0.waitingPlacementID == placement
              } == true }) ?? true else { throw DispatchError.invalidOffers }
        try requireCurrent(preview)
        try record(result, Self.assignmentLatency(since: startedAt))
        return result
    }

    private func executeSlice(
        _ request: ClusterWorkerPlanSliceRequest, binding: ClusterAssignmentBinding, preview: Preview,
        participants: [DaemonClusterControlLinks.Link] = [], subject: String?, permitsSecretDelivery: Bool, deliverSecrets: Bool,
        requireAuthorization: @escaping @Sendable () throws -> Void,
        authorizeReceipt: @escaping @Sendable () throws -> Void, record: (ClusterWorkerExecuteSliceResult, UInt64?) throws -> Void
    ) async throws -> ClusterWorkerExecuteSliceResult? {
        let result: ClusterWorkerExecuteSliceResult
        let link: DaemonClusterControlLinks.Link
        let startedAt = ContinuousClock.now
        do {
            link = try currentLink(node: request.targetNodeUUID, preview: preview)
            let requireParticipants: @Sendable () throws -> Void = {
                try requireCurrent(preview)
                guard links.areCurrent(participants + [link]) else { throw DispatchError.workerUnavailable(request.targetNodeUUID) }
                try requireEnrolledWorkers(participants + [link], authority: preview.authority)
            }
            let requireLiveParticipants: @Sendable () throws -> Void = {
                try requireAuthorization()
                try requireParticipants()
            }
            let authorize: @Sendable () throws -> Void
            let authorizeReply: @Sendable () throws -> Void
            if let target = try DaemonClusterSecretDelivery.target(for: request) {
                guard permitsSecretDelivery, let secretDelivery else { throw ClusterSecretBindingError.missing }
                authorize = {
                    try Task.checkCancellation()
                    try requireLiveParticipants()
                    guard try currentLink(node: target.node, authority: preview.authority).id == link.id else {
                        throw DispatchError.workerUnavailable(target.node)
                    }
                    try secretDelivery.requirePolicy(target)
                }
                authorizeReply = authorize
                if deliverSecrets {
                    try await secretDelivery.deliver(target, slice: request, binding: binding, on: link.session,
                        recorder: auditRecorder, subject: subject, authorize: authorize) { scope in
                        guard try links.recordIfCurrent(link, requiring: participants, {
                            try requireAuthorization()
                            try requireCurrent(preview)
                            try link.session.requireUnfenced()
                            try repository.requireActiveWorker(
                                target.node, authority: preview.authority, presentedLeaf: .server(link.session.worker.certificateSHA256)
                            )
                            try secretDelivery.requirePolicy(target)
                            try secretDelivery.store.events.recordClusterSecretDelivered(operation: request.operationUUID, binding: scope)
                        }) else { throw DispatchError.workerUnavailable(target.node) }
                    }
                }
            } else {
                authorize = requireLiveParticipants
                authorizeReply = {
                    try authorizeReceipt()
                    try requireParticipants()
                }
            }
            result = try await executeRemoteSlice(
                request, on: link, confirmation: binding.nodePlanSHA256,
                timeout: .seconds(request.start == nil ? 300 : request.timeoutSeconds), subject: subject,
                authorizeReply: authorizeReply, authorize: authorize
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try requireCurrent(preview)
            try requireAuthorization()
            return nil
        }
        try requireCurrent(preview)
        if let placement = result.waitingPlacementID,
           preview.gates[request.targetNodeUUID]?.contains(where: { $0.waitingPlacementID == placement }) != true {
            throw DispatchError.invalidOffers
        }
        var recorded = false
        try links.recordIfCurrent(link, requiring: participants) {
            do { try link.session.requireUnfenced() }
            catch ClusterEnrolledLinkError.unauthorizedPeer { return }
            try requireCurrent(preview)
            try requireEnrolledWorkers(participants + [link], authority: preview.authority)
            try record(result, Self.assignmentLatency(since: startedAt))
            recorded = true
        }
        if !recorded { try requireCurrent(preview) }
        return recorded ? result : nil
    }

    private func workerRetainsWait(
        _ request: ClusterWorkerPlanSliceRequest, binding: ClusterAssignmentBinding, preview: Preview,
        subject: String?, requireAuthorization: @escaping @Sendable () throws -> Void
    ) async throws -> Bool {
        let node = request.targetNodeUUID
        do {
            let link = try currentLink(node: node, preview: preview)
            let report = try await link.session.acceptedGeneration(
                .init(targetNodeUUID: node, projectUUID: binding.projectUUID, clusterOperationUUID: request.operationUUID),
                timeout: .seconds(5), recorder: auditRecorder, subject: subject
            ) {
                try requireAuthorization()
                guard try currentLink(node: node, preview: preview).id == link.id else {
                    throw DispatchError.workerUnavailable(node)
                }
            }
            return try currentLink(node: node, preview: preview).id == link.id
                && report?.matches(binding, operationUUID: request.operationUUID) == true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try requireAuthorization()
            try requireCurrent(preview)
            return false
        }
    }

    static func assignmentLatency(since start: ContinuousClock.Instant) -> UInt64? {
        UInt64(exactly: (start.duration(to: .now) / .milliseconds(1)).rounded(.down))
    }

    struct DependencyEvidence: Sendable {
        let facts: [ClusterDependencyFact]
        let sources: [DaemonClusterControlLinks.Link]

        func satisfies(_ gates: [ClusterLifecycleDependencyGate], operation: UUID) throws -> Bool {
            let byTarget = Dictionary(uniqueKeysWithValues: facts.map { ($0.target, $0) })
            return try gates.allSatisfy { gate in
                guard let fact = byTarget[gate.required] else { return false }
                return try gate.matches(fact, operationUUID: operation)
            }
        }

        func controlEvidence(dispatch: DaemonClusterWorkerLifecycleDispatch, authority: ClusterWorkerRemovalAuthority,
                             authorize: @escaping @Sendable () throws -> Void) throws -> ClusterControlDependencyEvidence {
            try ClusterControlDependencyEvidence(facts: facts) {
                try authorize()
                guard try dispatch.repository.controlAuthority() == authority, dispatch.links.areCurrent(sources) else {
                    throw ClusterDependencyFactError.unauthorizedSource
                }
                for source in sources {
                    do {
                        try source.session.requireUnfenced()
                        try dispatch.repository.requireActiveWorker(source.target.nodeUUID, authority: authority,
                            presentedLeaf: .server(source.session.worker.certificateSHA256))
                    } catch {
                        throw ClusterDependencyFactError.unauthorizedSource
                    }
                }
            }
        }
    }

    private func gather(
        _ gates: [ClusterLifecycleDependencyGate], operation: UUID, bindings: [UUID: ClusterAssignmentBinding],
        preview: Preview, control: ControlCallbacks?, requireAuthorization: () throws -> Void
    ) async throws -> DependencyEvidence? {
        guard !gates.isEmpty else { throw DispatchError.invalidOffers }
        try Task.checkCancellation()
        try requireCurrent(preview)
        let grouped = Dictionary(grouping: Set(gates.map(\.required)), by: \.nodeUUID)
        var observed: [ClusterDependencyFact] = []
        var participants: [DaemonClusterControlLinks.Link] = []
        do {
            for source in grouped.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard let binding = bindings[source] else { throw DispatchError.invalidOffers }
                let local = source == preview.authority.controlNodeUUID
                let link = try local ? nil : currentLink(node: source, preview: preview)
                if let link { participants.append(link) }
                let requested = grouped[source, default: []].sorted { $0.placementID.uuidString < $1.placementID.uuidString }
                for offset in stride(from: 0, to: requested.count, by: 256) {
                    try requireAuthorization()
                    let page = Array(requested[offset..<min(offset + 256, requested.count)])
                    let facts: [ClusterDependencyFact]
                    if let link {
                        facts = try await collectReadiness(.init(
                            targetNodeUUID: source, operationUUID: operation, binding: binding, targets: page
                        ), on: link, timeout: .seconds(40))
                        guard try currentLink(node: source, preview: preview).id == link.id else { return nil }
                    } else {
                        guard let control else { throw DispatchError.invalidOffers }
                        facts = try await control.collect(page, binding, operation)
                    }
                    guard facts.count == page.count, Set(facts.map(\.target)) == Set(page),
                          facts.allSatisfy({ $0.clusterOperationUUID == operation }) else { throw DispatchError.invalidOffers }
                    observed.append(contentsOf: facts)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try requireCurrent(preview)
            try requireAuthorization()
            return nil
        }
        try requireCurrent(preview)
        guard links.areCurrent(participants) else { return nil }
        return DependencyEvidence(facts: observed, sources: participants)
    }

    private func forward(
        _ evidence: DependencyEvidence, to request: ClusterWorkerPlanSliceRequest, binding: ClusterAssignmentBinding,
        preview: Preview, requireAuthorization: () throws -> Void
    ) async throws -> [DaemonClusterControlLinks.Link]? {
        do {
            let link = try currentLink(node: request.targetNodeUUID, preview: preview)
            let participants = evidence.sources + [link]
            for offset in stride(from: 0, to: evidence.facts.count, by: 256) {
                try requireAuthorization()
                guard links.areCurrent(participants) else { return nil }
                try await deliverReadiness(.init(
                    targetNodeUUID: request.targetNodeUUID, operationUUID: request.operationUUID, binding: binding,
                    facts: Array(evidence.facts[offset..<min(offset + 256, evidence.facts.count)])
                ), on: link, timeout: .seconds(5))
            }
            guard links.areCurrent(participants) else { return nil }
            try requireCurrent(preview)
            return participants
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try requireCurrent(preview)
            try requireAuthorization()
            return nil
        }
    }

    func collectReadiness(
        _ request: ClusterWorkerReadinessCollection, on link: DaemonClusterControlLinks.Link, timeout: Duration,
        authorize: @escaping @Sendable () throws -> Void = {}
    ) async throws -> [ClusterDependencyFact] {
        try await link.session.collectReadiness(request, timeout: timeout, recorder: auditRecorder,
                                               subject: ClusterNodeID(uuid: link.authority.controlNodeUUID).rawValue) {
            try authorize()
            try requireCurrentReadinessLink(link)
        }
    }

    func deliverReadiness(
        _ request: ClusterWorkerReadinessDelivery, on link: DaemonClusterControlLinks.Link, timeout: Duration,
        authorize: @escaping @Sendable () throws -> Void = {}
    ) async throws {
        try await link.session.deliverReadiness(request, timeout: timeout, recorder: auditRecorder,
                                               subject: ClusterNodeID(uuid: link.authority.controlNodeUUID).rawValue) {
            try authorize()
            try requireCurrentReadinessLink(link)
        }
    }

    private func requireCurrentReadinessLink(_ link: DaemonClusterControlLinks.Link) throws {
        guard links.areCurrent([link]) else { throw DispatchError.workerUnavailable(link.target.nodeUUID) }
        try repository.requireActiveWorker(link.target.nodeUUID, authority: link.authority,
                                           presentedLeaf: .server(link.session.worker.certificateSHA256))
    }

    private func requireCurrent(_ preview: Preview) throws {
        guard try repository.controlAuthority() == preview.authority else { throw DispatchError.controlUnavailable }
    }

    func restore(
        offers: [UUID: ClusterAssignmentOffer], operationUUID: UUID, timeoutSeconds: Int, parallelism: Int,
        commitment: ClusterPlanCommitment, expectedClusterSHA256: String, clusterUUID: UUID, membershipEpoch: Int64,
        authoritySHA256: String, authorityGeneration: Int64, delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]? = nil,
        includesControl: Bool = false, runtimeProvider: RuntimeProviderSelection? = nil
    ) throws -> Preview {
        try commitment.requireConfirmation(expectedClusterSHA256)
        guard let authority = try repository.controlAuthority(), authority.clusterUUID == clusterUUID,
              authority.membershipEpoch == membershipEpoch, authority.authoritySHA256 == authoritySHA256,
              authority.authorityGeneration == authorityGeneration else { throw DispatchError.controlUnavailable }
        return try restore(offers: offers, operationUUID: operationUUID, timeoutSeconds: timeoutSeconds,
                           parallelism: parallelism, nodePlans: commitment.nodePlans,
                           expectedClusterSHA256: expectedClusterSHA256, authority: authority, delegatedImageTrust: delegatedImageTrust,
                           includesControl: includesControl, runtimeProvider: runtimeProvider)
    }

    func restore(
        offers: [UUID: ClusterAssignmentOffer], operationUUID: UUID, timeoutSeconds: Int, parallelism: Int,
        nodePlans: [ClusterNodePlanReference], expectedClusterSHA256: String, authority: ClusterWorkerRemovalAuthority,
        delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]? = nil, externallyVerified: Set<UUID> = [],
        includesControl: Bool = false, runtimeProvider: RuntimeProviderSelection? = nil
    ) throws -> Preview {
        let (requests, graph, _) = try prepare(
            offers: offers, operationUUID: operationUUID, command: .up,
            timeoutSeconds: timeoutSeconds, parallelism: parallelism, authority: authority,
            restoredTrust: delegatedImageTrust ?? [:], externallyVerified: externallyVerified, includesControl: includesControl,
            runtimeProvider: runtimeProvider
        )
        let edges = graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }
        let commitment = try ClusterPlanCommitment(nodePlans: nodePlans, crossNodeDependencyEdges: Array(edges))
        try commitment.requireConfirmation(expectedClusterSHA256)
        guard commitment.nodePlans.count == requests.count,
              zip(commitment.nodePlans, requests).allSatisfy({ entry, request in
                  entry.nodeUUID == request.targetNodeUUID && entry.assignmentGeneration == request.offer?.generation
              }) else { throw DispatchError.invalidOffers }
        return try buildPreview(commitment: commitment, authority: authority, requests: requests, graph: graph, externallyVerified: externallyVerified)
    }

    func restoreRetainedStart(
        requests: [ClusterWorkerPlanSliceRequest], plan: ClusterInitialUpJournal.RetainedStartPlan,
        graph: ClusterReplicaActionGraph, authority: ClusterWorkerRemovalAuthority
    ) throws -> Preview {
        let references = try plan.nodes.map {
            try ClusterNodePlanReference(nodeUUID: $0.nodeUUID, assignmentGeneration: $0.binding.generation, nodePlanSHA256: $0.binding.nodePlanSHA256)
        }
        let edges = graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }
        let commitment = try ClusterPlanCommitment(nodePlans: references, crossNodeDependencyEdges: Array(edges))
        guard plan.nodes.count == requests.count,
              try zip(plan.nodes, requests).allSatisfy({ node, request in
                  let binding = try request.offer?.confirmed(nodePlanSHA256: node.binding.nodePlanSHA256)
                  return request.command == .start && request.operationUUID == plan.operationUUID &&
                      request.targetNodeUUID == node.nodeUUID && binding == node.binding
              }) else { throw DispatchError.invalidOffers }
        let leaves = Dictionary(uniqueKeysWithValues: plan.nodes.compactMap { node in node.serverSHA256.map { (node.nodeUUID, $0) } })
        return try buildPreview(commitment: commitment, authority: authority, requests: requests, graph: graph, pinnedWorkerLeaves: leaves)
    }

    private func currentLink(node: UUID, preview: Preview) throws -> DaemonClusterControlLinks.Link {
        let link = try currentLink(node: node, authority: preview.authority)
        if let leaf = preview.pinnedWorkerLeaves[node], leaf != link.session.worker.certificateSHA256 {
            throw DispatchError.workerUnavailable(node)
        }
        return link
    }

    func restoreReplacement(
        offers: [UUID: ClusterAssignmentOffer], reservation: ClusterInitialUpJournal.ReplacementReservation,
        timeoutSeconds: Int, parallelism: Int, authority: ClusterWorkerRemovalAuthority,
        delegatedImageTrust: [String: ClusterDelegatedImageTrustBundle]?
    ) throws -> Preview {
        let peers = Set(reservation.peers.map(\.node))
        let source = reservation.retainsSource ? reservation.loss.source : nil
        let (requests, graph, _) = try prepare(
            offers: offers, operationUUID: reservation.destinationOperation, command: .up, timeoutSeconds: timeoutSeconds,
            parallelism: parallelism, authority: authority, restoredTrust: delegatedImageTrust ?? [:],
            externallyVerified: peers, includesControl: reservation.controlManifestPath != nil,
            isolatedSource: source.map { ($0, reservation.sourceGeneration) }
        )
        let references = try (reservation.destinations.map { ($0.node, $0.binding) } + reservation.peers.map { ($0.node, $0.binding) }).map {
            try ClusterNodePlanReference(nodeUUID: $0.0, assignmentGeneration: $0.1.generation, nodePlanSHA256: $0.1.nodePlanSHA256)
        }
        let edges = graph.dependencies.filter { $0.dependent.nodeUUID != $0.prerequisite.nodeUUID }
        let commitment = try ClusterPlanCommitment(nodePlans: references, crossNodeDependencyEdges: Array(edges))
        try commitment.requireConfirmation(reservation.destinationPlanSHA256)
        guard commitment.nodePlans.count == requests.count,
              zip(commitment.nodePlans, requests).allSatisfy({ reference, request in
                  reference.nodeUUID == request.targetNodeUUID && reference.assignmentGeneration == request.offer?.generation
              }) else { throw DispatchError.invalidOffers }
        let destinationLeaves: [(UUID, String)] = reservation.destinations.compactMap { destination in
            destination.serverSHA256.map { (destination.node, $0) }
        }
        let leaves = Dictionary(uniqueKeysWithValues: destinationLeaves + reservation.peers.map { ($0.node, $0.serverSHA256) })
        return try buildPreview(commitment: commitment, authority: authority, requests: requests, graph: graph,
                                externallyVerified: peers, isolatedSource: source, pinnedWorkerLeaves: leaves)
    }

    private func buildPreview(
        commitment: ClusterPlanCommitment, authority: ClusterWorkerRemovalAuthority,
        requests: [ClusterWorkerPlanSliceRequest], graph: ClusterReplicaActionGraph, externallyVerified: Set<UUID> = [],
        isolatedSource: UUID? = nil, pinnedWorkerLeaves: [UUID: String] = [:]
    ) throws -> Preview {
        if let isolatedSource {
            guard Set(graph.replicas.map(\.nodeUUID)).subtracting([isolatedSource]) == Set(commitment.nodePlans.map(\.nodeUUID)),
                  Set(commitment.crossNodeDependencyEdges) == graph.dependencies.filter({ $0.dependent.nodeUUID != $0.prerequisite.nodeUUID })
            else { throw DispatchError.invalidOffers }
        } else {
            try graph.requireMatchingCommitment(commitment)
        }
        var gates: [UUID: [ClusterLifecycleDependencyGate]] = [:]
        for request in requests {
            gates[request.targetNodeUUID] = try graph.lifecycleGates(
                for: request.targetNodeUUID, projectUUID: graph.projectUUID, generations: request.assignmentGenerations, direction: .start
            )
        }
        return Preview(commitment: commitment, authority: authority, requests: requests, gates: gates,
                       externallyVerified: externallyVerified, pinnedWorkerLeaves: pinnedWorkerLeaves)
    }

    private func prepare(
        offers: [UUID: ClusterAssignmentOffer], operationUUID: UUID, command: ClusterWorkerPlanSliceRequest.Command,
        timeoutSeconds: Int, parallelism: Int, authority: ClusterWorkerRemovalAuthority,
        restoredTrust: [String: ClusterDelegatedImageTrustBundle]? = nil, externallyVerified: Set<UUID> = [],
        includesControl: Bool = false,
        isolatedSource: (node: UUID, generation: Int64)? = nil, runtimeProvider: RuntimeProviderSelection? = nil
    ) throws -> ([ClusterWorkerPlanSliceRequest], ClusterReplicaActionGraph, HostwrightManifest) {
        guard (1...ClusterPlanCommitment.maximumNodes).contains(offers.count),
              let first = offers.values.first,
              offers[authority.controlNodeUUID] == nil || (includesControl && command == .up),
              externallyVerified.isSubset(of: Set(offers.keys)),
              Set(offers.values.map(\.assignmentUUID)).count == offers.count,
              Set(offers.values.map(\.fencingToken)).count == offers.count,
              offers.values.allSatisfy({ $0.projectUUID == first.projectUUID && $0.inputs == first.inputs }) else {
            throw DispatchError.invalidOffers
        }
        let manifest = try ManifestValidator.validated(first.inputs.canonicalManifest)
        let placements = try JSONDecoder().decode(
            ClusterPlacementMap.self, from: Data(first.inputs.canonicalPlacementMapJSON.utf8)
        )
        let expectedNodes = Set(placements.replicas.map(\.nodeUUID)).subtracting(isolatedSource.map { [$0.node] } ?? [])
        guard placements.projectUUID == first.projectUUID,
              expectedNodes == Set(offers.keys),
              try ManifestCanonicalEncoder.encode(manifest) == first.inputs.canonicalManifest else {
            throw DispatchError.invalidOffers
        }
        let graph = try ClusterReplicaActionGraph(manifest: manifest, placements: placements, controlNodeUUID: authority.controlNodeUUID)
        let services = Dictionary(uniqueKeysWithValues: manifest.services.map { ($0.name, $0) })
        if let edge = graph.dependencies.first(where: { edge in
            guard edge.dependent.nodeUUID != edge.prerequisite.nodeUUID else { return false }
            guard command == .up else { return true }
            guard edge.condition == .ready, let source = services[edge.prerequisite.serviceName] else { return false }
            return source.health != nil
        }) {
            throw ClusterPlanCommitmentError.crossNodeDependency(
                dependent: edge.dependent.serviceName, prerequisite: edge.prerequisite.serviceName
            )
        }

        let remoteOffers = offers.filter { $0.key != authority.controlNodeUUID }
        let needsDelegation = command == .up && manifest.imageTrust != nil && !remoteOffers.isEmpty
        let delegated: [String: ClusterDelegatedImageTrustBundle]
        if let restoredTrust {
            let keys = needsDelegation ? Set(remoteOffers.keys.filter { !externallyVerified.contains($0) }.map { $0.uuidString.lowercased() }) : []
            guard Set(restoredTrust.keys) == keys else { throw ClusterDelegatedImageTrustError.bindingMismatch }
            delegated = restoredTrust
        } else if needsDelegation {
            guard let imageTrustStore else { throw DispatchError.invalidOffers }
            let services = Dictionary(grouping: graph.replicas.filter { remoteOffers[$0.nodeUUID] != nil }, by: \.nodeUUID)
                .mapValues { Set($0.map(\.serviceName)) }
            let bundles = try ClusterWorkerImageTrust.delegate(
                manifest: manifest, servicesByNode: services, offers: remoteOffers,
                control: authority.controlNodeUUID, operation: operationUUID, store: imageTrustStore
            )
            delegated = Dictionary(uniqueKeysWithValues: bundles.map { ($0.key.uuidString.lowercased(), $0.value) })
        } else {
            delegated = [:]
        }

        let endpointServices = command == .up ? ClusterGatewayPlacementValidation.endpointServices(manifest: manifest, graph: graph) : []
        var generations = offers.mapValues(\.generation)
        if let isolatedSource { generations[isolatedSource.node] = isolatedSource.generation }
        let slices = try offers.sorted { $0.key.uuidString < $1.key.uuidString }.map { node, offer in
            return try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: node, operationUUID: operationUUID, offer: offer, command: command,
                timeoutSeconds: timeoutSeconds, parallelism: parallelism, assignmentGenerations: generations, imageTrust: delegated[node.uuidString.lowercased()],
                endpointSlice: endpointServices.isEmpty ? nil : .init(projectUUID: graph.projectUUID, nodeUUID: node, services: endpointServices),
                runtimeProvider: runtimeProvider
            )
        }
        return (slices, graph, manifest)
    }

    func currentLink(node: UUID, authority: ClusterWorkerRemovalAuthority) throws -> DaemonClusterControlLinks.Link {
        guard let link = links.link(for: node), link.authority == authority else { throw DispatchError.workerUnavailable(node) }
        try requireEnrolledWorkers([link], authority: authority)
        return link
    }

    func requireEnrolledWorkers(_ participants: [DaemonClusterControlLinks.Link], authority: ClusterWorkerRemovalAuthority) throws {
        for participant in participants {
            try repository.requireActiveWorker(participant.target.nodeUUID, authority: authority,
                presentedLeaf: .server(participant.session.worker.certificateSHA256))
        }
    }
}
