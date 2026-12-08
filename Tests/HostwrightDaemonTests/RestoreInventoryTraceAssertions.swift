import CryptoKit
import Foundation
import HostwrightControlPlane
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

func assertRestoreInventoryTraces(
    _ request: ClusterRestoreInventoryRequest, payload: Data,
    control: (SQLiteStateStore, TamperEvidentAuditTrail), worker: (SQLiteStateStore, TamperEvidentAuditTrail)
) throws {
    let wire = try DaemonClusterRestoreInventory.Request.decode(payload)
    XCTAssertEqual(wire.scope, request)
    let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    let operation = request.recoveryUUID.uuidString.lowercased()
    let node = request.workerNodeUUID.uuidString.lowercased()

    for ((state, trail), outcomes) in [(control, ["issued", "verified"]), (worker, ["accepted", "observed"])] {
        try state.withValidatedConnection(readOnly: true) { connection in
            let traces = try connection.query("""
                SELECT json_extract(payload_json_redacted, '$.clusterOperationUUID'),
                       json_extract(payload_json_redacted, '$.nodeUUID')
                FROM event_ledger WHERE type = 'cluster.link.restore-inventory'
                """)
            XCTAssertEqual(traces, [[operation.uppercased(), node.uppercased()]])
        }
        let bytes = try trail.exportVerified()
        XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(bytes).health, .healthy)
        let records = try JSONDecoder().decode(AuditExportBundle.self, from: bytes).records.map(\.record)
            .filter { $0.reasonCode.hasPrefix("cluster.link.restore-inventory.") }
        XCTAssertEqual(records.map(\.outcome), outcomes)
        for record in records {
            XCTAssertEqual(record.operationRef, operation)
            XCTAssertEqual(record.requestID, wire.nonce.uuidString.lowercased())
            XCTAssertEqual(record.target, "cluster.node.\(node)")
            XCTAssertEqual(record.payloadDigest, "sha256:\(digest)")
        }
    }
}
