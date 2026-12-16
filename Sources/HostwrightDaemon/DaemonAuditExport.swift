import Foundation
import HostwrightControlPlane
import HostwrightState
import Synchronization

/// Each request goes through the normal audit.get authorization. Keep a single
/// immutable snapshot because reading a page can itself advance the live chain.
final class DaemonAuditExport: Sendable {
    private struct Snapshot {
        let id = UUID().uuidString.lowercased()
        let owner: LocalSubject
        let bytes: Data
        let expiry: ContinuousClock.Instant
        var offset = 0
    }

    private let active = Mutex<Snapshot?>(nil)

    func response(
        request: ControlRequestEnvelope, subject: LocalSubject,
        now: @Sendable () -> ContinuousClock.Instant = { .now },
        export: () throws -> Data
    ) throws -> ControlResponseEnvelope {
        func failure(_ code: String, _ message: String) -> ControlResponseEnvelope {
            .init(requestID: request.requestID, status: .rejected, reasonCode: .invalidRequest,
                  error: .init(code: code, message: message))
        }
        guard let body = request.body else {
            let bytes = try export()
            guard bytes.count <= 750 * 1024 else {
                return failure("auditPagingRequired", "Use hostwright audit export for this audit trail.")
            }
            return .init(requestID: request.requestID, status: .completed, reasonCode: .completed,
                         result: .object(["encoding": .string("base64"), "payload": .string(bytes.base64EncodedString())]))
        }
        guard case .object(let fields) = body, case .integer(let offset)? = fields["offset"], offset >= 0 else {
            return failure("invalidAuditPage", "Invalid audit export page.")
        }
        return try active.withLock { current in
            if let snapshot = current, snapshot.expiry <= now() { current = nil }
            if offset == 0 && fields.count == 1 {
                guard current == nil || current?.owner == subject else {
                    return failure("auditExportBusy", "Another audit export is in progress.")
                }
                let bytes = try export()
                guard (1...AuditExportLimits.maximumBytes).contains(bytes.count) else {
                    return failure("auditExportSize", "Audit export exceeds the supported size.")
                }
                current = Snapshot(owner: subject, bytes: bytes, expiry: now().advanced(by: .seconds(180)))
            } else {
                guard fields.count == 2, case .string(let id)? = fields["snapshot"],
                      let snapshot = current, snapshot.id == id, snapshot.owner == subject,
                      snapshot.offset == offset else {
                    return failure("invalidAuditPage", "Invalid or expired audit export page.")
                }
            }
            guard let snapshot = current else { throw AuditTrailError.invalidInput("missing snapshot") }
            let end = min(snapshot.offset + AuditExportLimits.chunkBytes, snapshot.bytes.count)
            let payload = snapshot.bytes[snapshot.offset..<end].base64EncodedString()
            if end == snapshot.bytes.count {
                current = nil
            } else {
                if offset == 0 {
                    let id = snapshot.id
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(180))
                        self?.active.withLock { if $0?.id == id { $0 = nil } }
                    }
                }
                current?.offset = end
            }
            return .init(requestID: request.requestID, status: .completed, reasonCode: .completed, result: .object([
                "snapshot": .string(snapshot.id), "offset": .integer(offset), "total": .integer(Int64(snapshot.bytes.count)),
                "encoding": .string("base64"), "payload": .string(payload)
            ]))
        }
    }
}
