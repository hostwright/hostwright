import Foundation
@testable import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
@testable import HostwrightDaemon
import HostwrightState
import XCTest

final class DaemonClusterRemoteEventsTests: XCTestCase {
    func testEventWireBindsExactWorkerCursorAndAllowsVersionSkew() throws {
        let cluster = UUID()
        let node = UUID()
        let control = UUID()
        let leaf = String(repeating: "a", count: 64)
        let ca = String(repeating: "b", count: 64)
        let cursor = try HostwrightEventCursor(eventID: UUID().uuidString.lowercased(), eventSHA256: leaf).token
        let request = try DaemonClusterRemoteEvents.Request(
            nodeUUID: node, controlNodeUUID: control, sessionEpoch: 4, certificateGeneration: 2,
            certificateSHA256: leaf, after: cursor, controlRelease: "9.8.7"
        )
        let bytes = try request.encode()
        XCTAssertEqual(bytes.first, 49)
        XCTAssertEqual(try DaemonClusterRemoteEvents.Request.decode(bytes), request)
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Request.decode(Data([46]) + Data(bytes.dropFirst())))
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Request.decode(bytes + Data([10])))
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Request(
            nodeUUID: node, controlNodeUUID: control, sessionEpoch: 4, certificateGeneration: 2,
            certificateSHA256: leaf, after: HostwrightEventCursor.beginning
        ))
        let identity = try ClusterCertificateIdentity(
            clusterID: ClusterID(uuid: cluster), nodeID: ClusterNodeID(uuid: node),
            role: .nodeAgentServer, generation: ClusterCertificateGeneration(2)
        )
        func peer(_ sha: String) -> ClusterCertificatePeer {
            ClusterCertificatePeer(identity: identity, certificateSHA256: sha, authorityCertificateSHA256: ca,
                                   p256X963PublicKey: Data([1]), notValidBeforeMilliseconds: 1, notValidAfterMilliseconds: 100)
        }
        let reply = try DaemonClusterRemoteEvents.Reply(
            request: request, payload: .cursorIntegrityMismatch, workerRelease: "9.8.6"
        ).encode()
        XCTAssertEqual(try DaemonClusterRemoteEvents.Reply.decode(reply, for: request, worker: peer(leaf), release: "9.8.6").payload,
                       .cursorIntegrityMismatch)
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Reply.decode(reply, for: request, worker: peer(ca), release: "9.8.6"))
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Reply.decode(reply, for: request, worker: peer(leaf), release: "9.8.7"))
        let another = try DaemonClusterRemoteEvents.Request(
            nodeUUID: node, controlNodeUUID: control, sessionEpoch: 4, certificateGeneration: 2,
            certificateSHA256: leaf, after: cursor, controlRelease: "9.8.7"
        )
        XCTAssertNotEqual(request.requestUUID, another.requestUUID)
        XCTAssertThrowsError(try DaemonClusterRemoteEvents.Reply.decode(reply, for: another, worker: peer(leaf), release: "9.8.6")) {
            XCTAssertEqual($0 as? ClusterRemoteEventError, .invalidPage)
        }
    }
}
