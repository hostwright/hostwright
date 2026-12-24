import Foundation
import XCTest
@testable import HostwrightCore

final class ContractVersionsTests: XCTestCase {
    func testReleaseAndBreakingContractVersionsHaveOneAuthority() {
        XCTAssertNotNil(
            HostwrightIdentity.version.range(
                of: #"\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:dev\.[1-9][0-9]{0,2}|rc\.[1-9][0-9]?))?\z"#,
                options: .regularExpression
            )
        )
        XCTAssertEqual(
            HostwrightIdentity.version.split(separator: "-", maxSplits: 1).first.map { "v\($0)" },
            HostwrightIdentity.releaseTarget
        )
        XCTAssertEqual(HostwrightContractVersions.manifest, 3)
        XCTAssertEqual(HostwrightContractVersions.controlAPI, 2)
        XCTAssertEqual(HostwrightContractVersions.controlAPIRevision, "2.3")
        XCTAssertEqual(HostwrightContractVersions.clusterProtocol, 1)
        XCTAssertGreaterThanOrEqual(HostwrightContractVersions.stateSchema, 25)
        XCTAssertEqual(HostwrightContractVersions.runtimeProviderAPI, 2)
        XCTAssertEqual(HostwrightContractVersions.storageProviderAPI, 1)
        XCTAssertEqual(HostwrightContractVersions.networkProviderSPI, 1)
        XCTAssertEqual(HostwrightContractVersions.pluginABI, 1)
    }

    func testCapabilityCatalogIsDeterministicUniqueAndCoversEveryRoadmapPhase() throws {
        let report = HostwrightCapabilityCatalog.report
        let identifiers = report.capabilities.map(\.identifier)
        XCTAssertEqual(report.schemaVersion, 1)
        XCTAssertEqual(report.productVersion, HostwrightIdentity.version)
        XCTAssertEqual(report.releaseTarget, HostwrightIdentity.releaseTarget)
        XCTAssertEqual(report.contracts.manifest, HostwrightContractVersions.manifest)
        XCTAssertEqual(identifiers, identifiers.sorted())
        XCTAssertEqual(Set(identifiers).count, identifiers.count)

        let states: [String: HostwrightCapabilityState] = [
            "foundation.secure-subprocess": .stable,
            "distribution.installed-lifecycle": .stable,
            "distribution.release-evidence": .experimental,
            "runtime.apple-container-cli": .stable,
            "runtime.containerization": .stable,
            "manifest.restricted-parser": .stable,
            "manifest.v3": .experimental,
            "lifecycle.single-host": .experimental,
            "networking.ingress": .stable,
            "storage.persistent": .stable,
            "secrets.keychain": .experimental,
            "registries.authentication": .experimental,
            "gui.native": .experimental,
            "ci.distribution": .experimental,
            "distribution.vendor-tap": .experimental,
            "daemon.reconciliation": .experimental,
            "scheduler.optimization": .unavailable,
            "accelerators.host-native": .unavailable,
            "accelerators.guest-passthrough": .blocked,
            "interop.docker-compose": .unavailable,
            "interop.kubernetes": .unavailable,
            "cloud.control-plane": .unavailable,
            "multi-host.cluster": .experimental,
            "multi-host.ha": .unavailable,
            "team.mdm": .unavailable,
        ]
        for (identifier, expected) in states.sorted(by: { $0.key < $1.key }) {
            let capability = try XCTUnwrap(report.capabilities.first { $0.identifier == identifier }, identifier)
            XCTAssertEqual(capability.state, expected, identifier)
        }
        let required: Set<HostwrightEvidenceClass> = [
            .unitContract, .localIntegration, .liveRuntime, .migrationUpgrade,
            .securityAssessment, .resilienceChaos,
        ]
        for identifier in ["distribution.release-evidence", "runtime.apple-container-cli",
                           "runtime.containerization", "storage.persistent"] {
            let capability = try XCTUnwrap(report.capabilities.first { $0.identifier == identifier }, identifier)
            let expected = identifier == "distribution.release-evidence"
                ? required : required.union([.interopConformance])
            XCTAssertEqual(Set(capability.requiredEvidence), expected, identifier)
        }
    }

    func testReleaseGateRequiresLiveClusterEvidenceForTheTarget() throws {
        let release = try XCTUnwrap(HostwrightCapabilityCatalog.report.capabilities.first {
            $0.identifier == "release.ga"
        })
        XCTAssertEqual(release.state, .unavailable)
        XCTAssertEqual(release.title, "\(HostwrightIdentity.releaseTarget) general availability gate")
        XCTAssertEqual(release.phase, 7)
        XCTAssertEqual(release.issue, 560)
        XCTAssertTrue(release.requiredEvidence.contains(.multiHost))
        XCTAssertTrue(release.requiredEvidence.contains(.interopConformance))
        for required in [HostwrightEvidenceClass.localIntegration, .liveRuntime,
                         .distributionArtifact, .migrationUpgrade,
                         .securityAssessment, .resilienceChaos, .uxAccessibility] {
            XCTAssertTrue(release.requiredEvidence.contains(required))
        }
    }

    func testVerificationConstitutionIncludesEveryV002EvidenceClass() {
        XCTAssertEqual(
            Set(HostwrightEvidenceClass.allCases.map(\.rawValue)),
            Set([
                "unit-contract",
                "local-integration",
                "live-runtime",
                "hardware-benchmark",
                "distribution-artifact",
                "migration-upgrade",
                "security-assessment",
                "resilience-chaos",
                "multi-host",
                "interop-conformance",
                "ux-accessibility"
            ])
        )
    }

    func testCheckedInCurrentVersionGoldenMatchesProductionAuthority() throws {
        struct Golden: Decodable {
            let productVersion: String
            let releaseTarget: String
            let manifest: Int
            let controlAPI: Int
            let controlAPIRevision: String
            let clusterProtocol: Int
            let runtimeProviderAPI: Int
            let storageProviderAPI: Int
            let networkProviderSPI: Int
            let pluginABI: Int
            let stateSchema: Int
        }

        let data = try Data(contentsOf: contractRoot().appendingPathComponent("versions.json"))
        let golden = try JSONDecoder().decode(Golden.self, from: data)
        XCTAssertEqual(golden.productVersion, HostwrightIdentity.version)
        XCTAssertEqual(golden.releaseTarget, HostwrightIdentity.releaseTarget)
        XCTAssertEqual(golden.manifest, HostwrightContractVersions.manifest)
        XCTAssertEqual(golden.controlAPI, HostwrightContractVersions.controlAPI)
        XCTAssertEqual(golden.controlAPIRevision, HostwrightContractVersions.controlAPIRevision)
        XCTAssertEqual(golden.clusterProtocol, HostwrightContractVersions.clusterProtocol)
        XCTAssertEqual(try JSONDecoder().decode(HostwrightContractSnapshot.self, from: data), HostwrightCapabilityCatalog.report.contracts)
        XCTAssertEqual(golden.runtimeProviderAPI, HostwrightContractVersions.runtimeProviderAPI)
        XCTAssertEqual(
            golden.storageProviderAPI,
            HostwrightContractVersions.storageProviderAPI
        )
        XCTAssertEqual(
            golden.networkProviderSPI,
            HostwrightContractVersions.networkProviderSPI
        )
        XCTAssertEqual(golden.pluginABI, HostwrightContractVersions.pluginABI)
        XCTAssertEqual(golden.stateSchema, HostwrightContractVersions.stateSchema)
    }

    func testClusterCapabilityGoldenPreservesQualificationRequirements() throws {
        let fixture = try Data(contentsOf: contractRoot().appendingPathComponent("cluster-capability.json"))
        let golden = try JSONDecoder().decode(HostwrightCapability.self, from: fixture)
        let report = HostwrightCapabilityCatalog.report
        XCTAssertEqual(report.capabilities.first { $0.identifier == "multi-host.cluster" }, golden)
        XCTAssertEqual(golden.state, .experimental)
        XCTAssertEqual(golden.issue, 555)
        XCTAssertEqual(
            Set(golden.requiredEvidence),
            [.unitContract, .localIntegration, .liveRuntime, .distributionArtifact, .migrationUpgrade,
             .securityAssessment, .resilienceChaos, .multiHost]
        )
        XCTAssertEqual(report.capabilities.first { $0.identifier == "multi-host.ha" }?.state, .unavailable)
    }

    func testHistoricalContractSnapshotDoesNotInferNewRevisions() throws {
        let fixture = contractRoot().deletingLastPathComponent().appendingPathComponent("v0.0.2/versions.json")
        let historical = try JSONDecoder().decode(HostwrightContractSnapshot.self, from: Data(contentsOf: fixture))
        XCTAssertEqual(historical.controlAPI, 2)
        XCTAssertEqual(historical.stateSchema, 24)
        XCTAssertNil(historical.controlAPIRevision)
        XCTAssertNil(historical.clusterProtocol)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(historical)) as? [String: Any])
        XCTAssertNil(encoded["controlAPIRevision"])
        XCTAssertNil(encoded["clusterProtocol"])
    }

    private func contractRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("contracts/\(HostwrightIdentity.releaseTarget)", isDirectory: true)
    }
}
