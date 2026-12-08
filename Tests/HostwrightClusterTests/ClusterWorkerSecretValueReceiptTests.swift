import Foundation
import HostwrightControlPlane
@testable import HostwrightCluster
import HostwrightSecrets
import HostwrightState
import XCTest

final class ClusterWorkerSecretValueReceiptTests: XCTestCase {
    func testSecretValueFrameRejectsADifferentOperationAtTheExistingValueLimit() throws {
        let operation = UUID()
        let value = try HostwrightSecretValue(String(repeating: "a", count: HostwrightSecretValue.maximumByteCount))
        let frame = ClusterWorkerSecretValueWire.encodeValue(value, operation: operation)
        ClusterListenerDecoderHarness.evaluateWire(frame)
        XCTAssertEqual(try ClusterWorkerSecretValueWire.decodeValue(frame, operation: operation).utf8Data, value.utf8Data)
        XCTAssertThrowsError(try ClusterWorkerSecretValueWire.decodeValue(frame, operation: UUID()))
        XCTAssertThrowsError(try ClusterWorkerSecretValueWire.decodeValue(frame + Data([0x61]), operation: operation))
    }

    func testBothSecretReceiptsBindTheExactOperationAndContainNoSecretMaterial() throws {
        let digest = String(repeating: "a", count: 64)
        let binding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: UUID(), generation: 1,
            fencingToken: UUID(), manifestSHA256: digest, placementMapSHA256: digest, nodePlanSHA256: digest)
        let scope = try ClusterSecretBindingScope(assignmentUUID: binding.assignmentUUID, projectUUID: binding.projectUUID,
            nodeUUID: UUID(), workloadUUID: UUID(), generation: 1, serviceName: "web", name: "TOKEN")
        let request = ClusterWorkerSecretInstallRequest(operationUUID: UUID(), binding: binding, scope: scope)
        let encoded = try ControlPlaneCanonicalJSON.encode(request)
        let selector = ClusterOperationSelector.secretInstall
        XCTAssertEqual(try ClusterWorkerSecretValueWire.decodeRequest(encoded, selectorHeader: selector.traced(for: request.operationUUID))
            .operationUUID, request.operationUUID)
        XCTAssertThrowsError(try ClusterWorkerSecretValueWire.decodeRequest(encoded, selectorHeader: selector.traced(for: request.requestUUID))) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
        }
        for phase in [ClusterWorkerSecretValueWire.Receipt.Phase.ready, .installed] {
            let receipt = ClusterWorkerSecretValueWire.Receipt(request, phase: phase)
            let wire = try ControlPlaneCanonicalJSON.encode(receipt)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: String])
            XCTAssertEqual(Set(fields.keys), ["requestUUID", "operationUUID", "bindingUUID", "phase"])
            XCTAssertEqual(fields["operationUUID"].flatMap(UUID.init(uuidString:)), request.operationUUID)
            fields["operationUUID"] = UUID().uuidString
            let wrongOperation = try JSONDecoder().decode(ClusterWorkerSecretValueWire.Receipt.self,
                from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertNotEqual(wrongOperation, receipt)
        }
    }
}
