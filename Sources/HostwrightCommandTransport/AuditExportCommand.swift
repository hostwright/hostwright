import Foundation
import HostwrightCLI
import HostwrightControlPlane
import HostwrightState

extension HostwrightCommandRunner {
    static func auditExport(arguments: [String], environment: HostwrightCommandTransportEnvironment) -> CLIRunResult {
        do {
            let socket = try environment.socketPath()
            guard arguments == ["audit", "export"] ||
                    (socket.hasPrefix("/") && arguments == ["audit", "export", "--socket", socket]) else {
                return .init(standardError: "Use hostwright audit export with the configured local socket.\n", exitCode: 64)
            }
            let bytes = try readAuditPages(socket: socket, environment: environment)
            guard try TamperEvidentAuditTrail.verifyExport(bytes).health == .healthy,
                  let text = String(data: bytes, encoding: .utf8) else { throw InvalidAuditResponse() }
            return .init(standardOutput: text)
        } catch {
            return .init(standardError: "Audit export failed. Check audit read access and signed trail health.\n", exitCode: 1)
        }
    }

    private struct InvalidAuditResponse: Error {}

    static func readAuditPages(socket: String, environment: HostwrightCommandTransportEnvironment) throws -> Data {
        var bytes = Data()
        var snapshot: String?
        var size: Int?
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        repeat {
            guard ContinuousClock.now < deadline else { throw InvalidAuditResponse() }
            var fields: [String: ControlPlaneJSONValue] = ["offset": .integer(Int64(bytes.count))]
            if let snapshot { fields["snapshot"] = .string(snapshot) }
            let request = ControlRequestEnvelope(requestID: environment.requestID(), operation: "audit.export",
                                                 timeoutMilliseconds: 120_000, body: .object(fields))
            try request.validate()
            let reply = try environment.persistentSend(socket, request)
            try reply.validate()
            guard reply.requestID == request.requestID, reply.status == .completed, reply.reasonCode == .completed,
                  reply.error == nil, case .object(let page)? = reply.result, page.count == 5,
                  case .string("base64")? = page["encoding"], case .string(let id)? = page["snapshot"],
                  UUID(uuidString: id)?.uuidString.lowercased() == id, snapshot == nil || id == snapshot,
                  case .integer(let offset)? = page["offset"], offset == bytes.count,
                  case .integer(let total)? = page["total"], total > offset, total <= AuditExportLimits.maximumBytes,
                  size == nil || Int(total) == size,
                  case .string(let payload)? = page["payload"], let chunk = Data(base64Encoded: payload),
                  chunk.count == min(AuditExportLimits.chunkBytes, Int(total) - bytes.count),
                  chunk.base64EncodedString() == payload else { throw InvalidAuditResponse() }
            snapshot = id
            size = Int(total)
            bytes.append(chunk)
        } while bytes.count != size
        return bytes
    }
}
