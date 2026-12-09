import Foundation
import Network

enum ClusterOperationSelector: UInt8, CaseIterable, Sendable {
    case imagePreparation = 79
    case workerService = 82
    case serviceRelay = 83
    case restoreInventory = 84
    case workerRotation = 85
    case workerRemoval = 86
    case runRemovalProof = 87
    case runPreview = 88
    case runExecution = 89
    case planSlice = 90
    case planOffer = 91
    case executeSlice = 92
    case readinessDelivery = 93
    case readinessCollection = 94
    case acceptedGeneration = 95
    case gatewayReadiness = 96
    case rolloutPlan = 97
    case rolloutPreparation = 98
    case rolloutExecution = 99
    case replicaObservation = 100
    case replicaLogs = 101
    case replicaExec = 102
    case secretStage = 103
    case secretInstall = 104

    static let maximumBytes = 17

    struct Opened: Sendable {
        let stream: ClusterQUICStream
        let traced: Bool
        let authorize: @Sendable () throws -> Void
        let authorizeReply: @Sendable () throws -> Void
    }

    var requiresMatchingRelease: Bool {
        switch self {
        case .replicaObservation, .workerRotation, .workerRemoval, .runRemovalProof, .restoreInventory:
            false
        case .imagePreparation, .workerService, .serviceRelay, .runPreview, .runExecution,
             .planSlice, .planOffer, .executeSlice, .readinessDelivery, .readinessCollection,
             .acceptedGeneration, .gatewayReadiness, .rolloutPlan, .rolloutPreparation,
             .rolloutExecution, .replicaLogs, .replicaExec, .secretStage, .secretInstall:
            true
        }
    }

    var legacy: Data {
        switch self {
        case .imagePreparation: Data([52])
        case .workerService: Data([53])
        case .serviceRelay: Data([80])
        case .restoreInventory: Data([54])
        case .workerRotation: Data([44])
        case .workerRemoval: Data([43])
        case .runRemovalProof: Data([77])
        case .runPreview: Data([69])
        case .runExecution: Data([70])
        case .planSlice: Data([45])
        case .planOffer: Data([46])
        case .executeSlice: Data([47])
        case .readinessDelivery: Data([48])
        case .readinessCollection: Data([49])
        case .acceptedGeneration: Data([73])
        case .gatewayReadiness: Data([55])
        case .rolloutPlan: Data([65])
        case .rolloutPreparation: Data([66])
        case .rolloutExecution: Data([67])
        case .replicaObservation: Data([74])
        case .replicaLogs: Data([76])
        case .replicaExec: Data([81])
        case .secretStage: Data([56])
        case .secretInstall: Data([57])
        }
    }

    func matches(_ bytes: Data) -> Bool {
        bytes == legacy || bytes.first == rawValue
    }

    func traced(for operation: UUID) -> Data {
        withUnsafeBytes(of: operation.uuid) { Data([rawValue]) + Data($0) }
    }

    func validate(_ bytes: Data) throws {
        guard bytes == legacy || (bytes.first == rawValue && bytes.count == Self.maximumBytes) else {
            throw ClusterEnrolledLinkError.invalidHandshake
        }
    }

    func requireOperation(_ operation: UUID, in selector: Data) throws {
        guard selector == legacy || selector == traced(for: operation) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
    }

    func acknowledge(_ selector: Data, on stream: ClusterQUICStream) async throws {
        try validate(selector)
        if selector != legacy {
            try await stream.sendFrame(selector, maximumPayloadBytes: Self.maximumBytes)
        }
    }

    func open(
        operation: UUID, openStream: () async throws -> ClusterQUICStream,
        previouslyTraced: @escaping @Sendable () -> Bool, recordTrace: @Sendable () -> Void,
        authorizeReply: (@Sendable () throws -> Void)? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Opened {
        let requireReply = authorizeReply ?? authorize
        let probe = try await openStream()
        do {
            try authorize()
            if try await negotiate(operation, on: probe) {
                recordTrace()
                try authorize()
                return Opened(stream: probe, traced: true, authorize: authorize, authorizeReply: requireReply)
            }
        } catch {
            probe.cancel()
            throw error
        }
        probe.cancel()
        let requireLegacy: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard !previouslyTraced() else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        }
        let authorizeLegacy: @Sendable () throws -> Void = {
            try requireLegacy()
            try authorize()
        }
        try authorizeLegacy()
        let stream = try await openStream()
        do {
            try authorizeLegacy()
            try await stream.sendFrame(legacy, maximumPayloadBytes: 1)
            return Opened(stream: stream, traced: false, authorize: authorizeLegacy, authorizeReply: {
                try requireLegacy()
                try requireReply()
            })
        } catch {
            stream.cancel()
            throw error
        }
    }

    private func negotiate(_ operation: UUID, on stream: ClusterQUICStream) async throws -> Bool {
        let header = traced(for: operation)
        let acknowledgement: Data?
        do {
            try await stream.sendFrame(header, maximumPayloadBytes: Self.maximumBytes)
            acknowledgement = try await stream.receiveFrame(maximumPayloadBytes: Self.maximumBytes)
        } catch is NWError {
            try Task.checkCancellation()
            return false
        } catch ClusterQUICLinkError.closed {
            try Task.checkCancellation()
            return false
        }
        guard let acknowledgement else { return false }
        guard acknowledgement == header else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        return true
    }
}

extension ClusterQUICLink {
    func openOperationStream(
        _ selector: ClusterOperationSelector, operation: UUID, priority: ClusterLinkStreamPriority = .bulk,
        authorizeReply: (@Sendable () throws -> Void)? = nil, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterOperationSelector.Opened {
        try await selector.open(operation: operation, openStream: { try await openStream(priority: priority) },
            previouslyTraced: { self.tracesHandshake || self.acknowledgedOperationSelectors.withLock { $0.contains(selector) } },
            recordTrace: { self.acknowledgedOperationSelectors.withLock { _ = $0.insert(selector) } },
            authorizeReply: authorizeReply, authorize: authorize)
    }
}
