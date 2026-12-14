import Foundation
@testable import HostwrightDistribution
import XCTest

final class DistributionUpgradeInventoryTests: XCTestCase {
    private typealias Inventory = DistributionUpgradeInventory

    private var current: [DistributionFileRecord] {
        DistributionLayout.payloadModes.map { path, mode in
            DistributionFileRecord(path: path, sha256: String(repeating: "d", count: 64), sizeBytes: 1, mode: mode)
        }
    }

    private var published: [DistributionFileRecord] {
        current.filter { !$0.path.hasPrefix(Inventory.blobRoot) } + Array(Inventory.publishedBlobs.values)
    }

    private func installed(_ files: [DistributionFileRecord], commit: String = Inventory.publishedCommit,
                           version: String = "0.0.2") -> DistributionInstallManifest {
        DistributionInstallManifest(schemaVersion: 4,
            artifactID: "hostwright-\(version)-macos-arm64-\(commit.prefix(12))", sourceCommit: commit,
            packageVersion: version, files: files.sorted { $0.path < $1.path }, createdDirectories: [])
    }

    func testPublishedStandaloneInstallationFromSignedArchive() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "v002-install-manifest", withExtension: "json"))
        XCTAssertEqual(try DistributionHash.sha256(fileURL: url),
                       "9e94fd5d97581efee4e3e22de9a10b32494c13ca2a381b6fd85bfce2fdb12f40")
        let manifest = try DistributionJSON.decode(DistributionInstallManifest.self, from: url)
        XCTAssertEqual(manifest.files.count, 24)
        XCTAssertEqual(manifest.schemaVersion, 4)
        XCTAssertEqual(manifest.sourceCommit, Inventory.publishedCommit)
        try manifest.validate()
    }

    func testPublishedInventoryRequiresExactSourceVersionAndWholeBlobSet() throws {
        try installed(published).validate()
        let other = String(repeating: "a", count: 40)
        try installed(current, commit: other, version: "0.0.3-dev.1").validate()
        XCTAssertThrowsError(try installed(published, commit: other).validate())
        XCTAssertThrowsError(try installed(published, version: "0.0.3").validate())
        XCTAssertThrowsError(try installed(current).validate())
        let blob = try XCTUnwrap(Inventory.publishedBlobs.values.first)
        let incomplete = published.filter { $0 != blob }
        let modern = try XCTUnwrap(current.first { $0.path.hasPrefix(Inventory.blobRoot) })
        XCTAssertThrowsError(try installed(incomplete + [modern]).validate())
        XCTAssertThrowsError(try installed(published + [modern]).validate())
        for altered in [
            DistributionFileRecord(path: blob.path, sha256: modern.sha256, sizeBytes: blob.sizeBytes, mode: blob.mode),
            DistributionFileRecord(path: blob.path, sha256: blob.sha256, sizeBytes: 1, mode: blob.mode),
            DistributionFileRecord(path: blob.path, sha256: blob.sha256, sizeBytes: blob.sizeBytes, mode: 0o755)
        ] {
            XCTAssertThrowsError(try installed(incomplete + [altered]).validate())
        }
    }

    func testUpgradeAndRollbackCannotClaimExistingUnownedBlobs() throws {
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: prefix.appendingPathComponent(Inventory.blobRoot),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let old = installed(published)
        let new = installed(current, commit: String(repeating: "c", count: 40), version: "0.0.3-dev.1")
        for (from, to) in [(old, new), (new, old)] {
            try Inventory.checkNewPaths(from: from, to: to, prefix: prefix)
            let file = try XCTUnwrap(to.files.first { $0.path.hasPrefix(Inventory.blobRoot) })
            let url = prefix.appendingPathComponent(file.path)
            let bytes = Data("unmanaged".utf8)
            try bytes.write(to: url)
            XCTAssertThrowsError(try Inventory.checkNewPaths(from: from, to: to, prefix: prefix))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            try FileManager.default.removeItem(at: url)
        }
    }

    func testTransactionOnlyRecognizesExactHistoricalBlobPaths() {
        for (path, blob) in Inventory.publishedBlobs {
            XCTAssertEqual(Inventory.historicalBlob(for: "backup/" + path), blob)
            XCTAssertEqual(Inventory.historicalBlob(for: "staged/" + path), blob)
            XCTAssertNil(Inventory.historicalBlob(for: "state/" + path))
            XCTAssertNil(Inventory.historicalBlob(for: "backup/" + path + "0"))
        }
    }
}
