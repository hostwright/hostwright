import HostwrightState
import XCTest

final class ClusterReplicaLogTailTests: XCTestCase {
    func testTailRedactsBeforeApplyingLineLimit() throws {
        let raw = "older\n{\"token\":\"synthetic-tail-token\"}\nready\n"
        let tail = try ClusterReplicaLogTail(lineLimit: 2, raw: raw)
        XCTAssertFalse(tail.text.contains("older"))
        XCTAssertFalse(tail.text.contains("synthetic-tail-token"))
        XCTAssertTrue(tail.text.hasSuffix("ready\n"))
        XCTAssertTrue(tail.truncated)
        XCTAssertNoThrow(try tail.requireValid(requestedLines: 2))
        XCTAssertThrowsError(try tail.requireValid(requestedLines: 1))
    }

    func testByteLimitKeepsValidUTF8AtTheTailBoundary() throws {
        let raw = String(repeating: "甲", count: ClusterReplicaLogTail.maximumTextBytes) + "!"
        let tail = try ClusterReplicaLogTail(lineLimit: 1, raw: raw)
        XCTAssertLessThanOrEqual(tail.text.utf8.count, ClusterReplicaLogTail.maximumTextBytes)
        XCTAssertTrue(tail.text.hasSuffix("甲!"))
        XCTAssertFalse(tail.text.contains("�"))
        XCTAssertTrue(tail.truncated)
        XCTAssertNoThrow(try tail.requireValid(requestedLines: 1))
    }
}
