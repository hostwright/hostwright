import Foundation
@testable import HostwrightDistribution
import XCTest

final class DistributionPackageLifecycleTests: XCTestCase {
    func testReleaseCandidateAndStablePackageVersionsFollowPublishedDevelopmentReceipts() throws {
        let versions = ["0.0.2-dev.11", "0.0.2-dev.12", "0.0.2-rc.1", "0.0.2-rc.2", "0.0.2-rc.99", "0.0.2"]
        let packages = try versions.map(DistributionPackageVersion.make(from:))
        XCTAssertEqual(packages, ["0.0.2.11", "0.0.2.12", "0.0.2.1001", "0.0.2.1002", "0.0.2.1099", "0.0.2.2000"])
        for (earlier, later) in zip(packages, packages.dropFirst()) {
            XCTAssertEqual(DistributionPackageVersion.compare(earlier, later), .orderedAscending)
            XCTAssertEqual(DistributionPackageVersion.compare(later, earlier), .orderedDescending)
        }
        XCTAssertEqual(try DistributionPackageVersion.make(from: "0.0.1"), "0.0.1")
        XCTAssertEqual(try DistributionPackageVersion.make(from: "0.0.2+qualification"), "0.0.2.2000")
    }

    func testReleasePackageChannelsRejectAmbiguousOrOutOfRangeIdentifiers() {
        for value in ["0.0.2-rc.0", "0.0.2-rc.01", "0.0.2-rc.100", "0.0.2-rc", "0.0.2-dev.1000", "0.0.2-dev.1001", "0.0.2-beta.1", "0.0.3-rc.100", "0.0.1-rc.1"] {
            XCTAssertThrowsError(try DistributionPackageVersion.make(from: value), value)
        }
    }

    func testNextReleaseLineKeepsChannelOrderAndUpgradesFromThePreviousStable() throws {
        let versions = ["0.0.2", "0.0.3-dev.1", "0.0.3-dev.999", "0.0.3-rc.1", "0.0.3-rc.99", "0.0.3"]
        let packages = try versions.map(DistributionPackageVersion.make(from:))
        XCTAssertEqual(packages, ["0.0.2.2000", "0.0.3.1", "0.0.3.999", "0.0.3.1001", "0.0.3.1099", "0.0.3.2000"])
        let bundles = try versions.map(DistributionDesktopBundleVersion.make(from:))
        XCTAssertEqual(bundles, ["2.2.0", "3.0.1", "3.0.999", "3.1.1", "3.1.99", "3.2.0"])
        for ordered in [packages, bundles] {
            for (earlier, later) in zip(ordered, ordered.dropFirst()) {
                XCTAssertEqual(DistributionPackageVersion.compare(earlier, later), .orderedAscending, "\(earlier) < \(later)")
            }
        }
        XCTAssertThrowsError(try DistributionPackageVersion.make(from: "0.0.3-dev.1000"))
        XCTAssertEqual(try DistributionPackageVersion.make(from: "0.1.0"), "0.1.0")
        XCTAssertEqual(try DistributionDesktopBundleVersion.make(from: "0.1.0"), "0.1.0")
        XCTAssertFalse(DistributionPackageVersion.isValid("0.0.٣.1001"))
        XCTAssertThrowsError(try DistributionPackageVersion.make(from: "0.0.٣-rc.1"))
    }

    func testDesktopBuildVersionsUseThreeComponentsAndPreserveChannelOrder() throws {
        let versions = ["0.0.2-dev.14", "0.0.2-rc.1", "0.0.2-rc.99", "0.0.2"]
        let bundles = try versions.map(DistributionDesktopBundleVersion.make(from:))
        XCTAssertEqual(bundles, ["2.0.14", "2.1.1", "2.1.99", "2.2.0"])
        XCTAssertTrue(bundles.allSatisfy { $0.split(separator: ".").count == 3 })
        for (earlier, later) in zip(bundles, bundles.dropFirst()) {
            XCTAssertEqual(DistributionPackageVersion.compare(earlier, later), .orderedAscending)
        }
        XCTAssertEqual(try DistributionDesktopBundleVersion.make(from: "0.0.2-rc.1+qualification"), "2.1.1")
    }

    func testQualificationVersionsMapMonotonicallyToApplePackageVersions() throws {
        XCTAssertEqual(
            try DistributionPackageVersion.make(from: "0.0.2-dev.7"),
            "0.0.2.7"
        )
        XCTAssertEqual(
            try DistributionPackageVersion.make(from: "0.0.2-dev.8"),
            "0.0.2.8"
        )
        XCTAssertEqual(
            DistributionPackageVersion.compare("0.0.2.7", "0.0.2.8"),
            .orderedAscending
        )
        XCTAssertThrowsError(
            try DistributionPackageVersion.make(from: "0.0.2-beta.1")
        )
        XCTAssertFalse(DistributionPackageVersion.isValid("0.0.2.01"))
    }

    func testPackageReceiptParserRequiresExactIdentifierVersionAndRootLocation() throws {
        let receipt: [String: Any] = [
            "pkgid": DistributionLayout.packageIdentifier,
            "pkg-version": "0.0.2.2",
            "install-location": "/",
            "volume": "/"
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: receipt,
            format: .xml,
            options: 0
        )
        XCTAssertEqual(
            try DistributionPackageReceiptParser.parse(data),
            DistributionPackageReceipt(
                identifier: DistributionLayout.packageIdentifier,
                version: "0.0.2.2",
                installLocation: "/",
                volume: "/"
            )
        )

        var appleRootReceipt = receipt
        appleRootReceipt["install-location"] = ""
        let appleRootData = try PropertyListSerialization.data(
            fromPropertyList: appleRootReceipt,
            format: .xml,
            options: 0
        )
        XCTAssertEqual(
            try DistributionPackageReceiptParser.parse(appleRootData),
            DistributionPackageReceipt(
                identifier: DistributionLayout.packageIdentifier,
                version: "0.0.2.2",
                installLocation: "/",
                volume: "/"
            )
        )

        for (key, value) in [
            ("pkgid", "dev.attacker.hostwright"),
            ("pkg-version", "0.0.2-dev.2"),
            ("install-location", "/tmp"),
            ("volume", "/Volumes/Other")
        ] {
            var tampered = receipt
            tampered[key] = value
            let tamperedData = try PropertyListSerialization.data(
                fromPropertyList: tampered,
                format: .xml,
                options: 0
            )
            XCTAssertThrowsError(
                try DistributionPackageReceiptParser.parse(tamperedData),
                "tampered receipt field \(key) must be rejected"
            )
        }

        appleRootReceipt["volume"] = "/Volumes/Other"
        let nonRootVolumeData = try PropertyListSerialization.data(
            fromPropertyList: appleRootReceipt,
            format: .xml,
            options: 0
        )
        XCTAssertThrowsError(try DistributionPackageReceiptParser.parse(nonRootVolumeData))

        appleRootReceipt["install-location"] = " "
        appleRootReceipt["volume"] = "/"
        let whitespaceLocationData = try PropertyListSerialization.data(
            fromPropertyList: appleRootReceipt,
            format: .xml,
            options: 0
        )
        XCTAssertThrowsError(try DistributionPackageReceiptParser.parse(whitespaceLocationData))
    }

    func testPackageOriginIsAdditiveAndBindsCurrentPayloadToNewestReceipt() throws {
        let manifest = makeInstallManifest(version: "0.0.2-dev.1")
        let origin = DistributionPackageOrigin(
            packageIdentifier: DistributionLayout.packageIdentifier,
            packageVersion: "0.0.2.1",
            mostRecentPackageReceiptVersion: "0.0.2.2"
        )
        let status = DistributionInstallationStatus(
            installationID: "11111111-1111-1111-1111-111111111111",
            generation: 3,
            prefix: "/usr/local",
            installedManifest: manifest,
            stateDatabasePath: nil,
            service: .notInstalled,
            rollbackOperationID: nil,
            packageOrigin: origin,
            updatedAt: "2026-07-15T12:00:00Z"
        )
        XCTAssertNoThrow(try status.validate())
        XCTAssertEqual(status.installationSource, .package)
        XCTAssertEqual(status.packageOrigin, origin)

        let encoded = try DistributionJSON.encode(status)
        let decoded = try JSONDecoder().decode(DistributionInstallationStatus.self, from: encoded)
        XCTAssertEqual(decoded, status)

        let legacy = DistributionInstallationStatus(
            installationID: "22222222-2222-2222-2222-222222222222",
            generation: 1,
            prefix: "/usr/local",
            installedManifest: manifest,
            stateDatabasePath: nil,
            service: .notInstalled,
            rollbackOperationID: nil,
            updatedAt: "2026-07-15T12:00:00Z"
        )
        XCTAssertNoThrow(try legacy.validate())
        XCTAssertNil(legacy.installationSource)
        XCTAssertNil(legacy.packageOrigin)
    }

    func testPackageOriginRejectsInstalledPayloadVersionMismatch() throws {
        let status = DistributionInstallationStatus(
            installationID: "33333333-3333-3333-3333-333333333333",
            generation: 1,
            prefix: "/usr/local",
            installedManifest: makeInstallManifest(version: "0.0.2-dev.1"),
            stateDatabasePath: nil,
            service: .notInstalled,
            rollbackOperationID: nil,
            packageOrigin: DistributionPackageOrigin(
                packageIdentifier: DistributionLayout.packageIdentifier,
                packageVersion: "0.0.2.2",
                mostRecentPackageReceiptVersion: "0.0.2.2"
            ),
            updatedAt: "2026-07-15T12:00:00Z"
        )

        XCTAssertThrowsError(try status.validate()) { error in
            XCTAssertEqual(
                error as? DistributionError,
                .lifecycleFailed(
                    "installation status package version does not match installed manifest"
                )
            )
        }
    }

    func testPostinstallEntrypointUsesOnlyLockedPackageLifecycleArguments() {
        let script = DistributionPackageScripts.postinstall(
            packageVersion: "0.0.2.2",
            teamIdentifier: "A1B2C3D4E5"
        )
        XCTAssertTrue(script.hasPrefix("#!/bin/sh\nset -eu\n"))
        XCTAssertTrue(script.contains("hostwright-dist' package-apply"))
        XCTAssertTrue(script.contains("--staged-root '/Library/Application Support/Hostwright/InstallerPayload'"))
        XCTAssertTrue(script.contains("--prefix '/usr/local'"))
        XCTAssertTrue(script.contains("--package-id 'dev.hostwright.cli'"))
        XCTAssertTrue(script.contains("--package-version '0.0.2.2'"))
        XCTAssertTrue(script.contains("--team-id 'A1B2C3D4E5'"))
        XCTAssertFalse(script.contains("TOKEN"))
        XCTAssertFalse(script.contains("PASSWORD"))
    }

    func testPreinstallEntrypointUsesArchivedCompanionAndLockedReadOnlyArguments() {
        let script = DistributionPackageScripts.preinstall(packageVersion: "0.0.2.9")
        XCTAssertTrue(script.hasPrefix("#!/bin/sh\nset -eu\n"))
        XCTAssertTrue(script.contains("script_directory=$(/usr/bin/dirname \"$0\")"))
        XCTAssertTrue(script.contains("\"$script_directory/hostwright-dist\" package-preflight"))
        XCTAssertTrue(script.contains("--candidate-manifest \"$script_directory/manifest.json\""))
        XCTAssertTrue(script.contains("--prefix '/usr/local'"))
        XCTAssertTrue(script.contains("--package-id 'dev.hostwright.cli'"))
        XCTAssertTrue(script.contains("--package-version '0.0.2.9'"))
        XCTAssertFalse(script.contains("InstallerPayload"))
        XCTAssertFalse(script.contains("package-apply"))
        XCTAssertFalse(script.contains("TOKEN"))
        XCTAssertFalse(script.contains("PASSWORD"))
    }

    private func makeInstallManifest(version: String) -> DistributionInstallManifest {
        let commit = String(repeating: "a", count: 40)
        let artifact = DistributionArtifactManifest(
            artifactID: "hostwright-\(version)-macos-arm64-\(commit.prefix(12))",
            packageVersion: version,
            sourceCommit: commit,
            sourceDirty: false,
            architecture: "arm64",
            createdAt: "2026-07-15T12:00:00Z",
            files: DistributionLayout.payloadModes.keys.sorted().map { path in
                DistributionFileRecord(
                    path: path,
                    sha256: String(repeating: "b", count: 64),
                    sizeBytes: 1,
                    mode: DistributionLayout.payloadModes[path]!
                )
            }
        )
        return DistributionInstallManifest(artifact: artifact, createdDirectories: [])
    }
}
