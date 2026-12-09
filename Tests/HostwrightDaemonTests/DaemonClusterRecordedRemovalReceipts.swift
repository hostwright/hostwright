#if HOSTWRIGHT_TEST_RUNTIME
import Foundation
import HostwrightCLI
@testable import HostwrightState
import XCTest

extension DaemonClusterRecordedMixedUpTests {
    func verifyRemovalReceipts(_ results: [CLIRunResult], down: ClusterInitialUpJournal.Entry, cleanup: Bool, manifestPin: String) throws {
        XCTAssertEqual(results.last?.exitCode, 0)
        guard !cleanup else { return }

        struct Receipt: Decodable {
            let downOperationUUID: UUID
            let downPlanSHA256: String
            let operationUUID: UUID
            let clusterPlanSHA256: String
            let retryArguments: [String]
        }

        let receipts = try results.map { try JSONDecoder().decode(Receipt.self, from: Data($0.standardOutput.utf8)) }
        let preview = try XCTUnwrap(receipts.first)
        XCTAssertNotEqual(preview.operationUUID, down.operationUUID)
        for receipt in receipts {
            XCTAssertEqual(receipt.downOperationUUID, down.operationUUID)
            XCTAssertEqual(receipt.downPlanSHA256, down.planSHA256)
            XCTAssertEqual(receipt.operationUUID, preview.operationUUID)
            XCTAssertEqual(receipt.clusterPlanSHA256, preview.clusterPlanSHA256)
            guard case .lifecycle(let options) = try CLICommand.parse(arguments: receipt.retryArguments) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            XCTAssertEqual(options.manifestSHA256, manifestPin)
        }
    }
}
#endif
