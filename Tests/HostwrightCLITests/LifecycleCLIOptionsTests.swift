import CryptoKit
import Foundation
import HostwrightCore
@testable import HostwrightCLI
import HostwrightRuntime
import Testing

@Suite
struct LifecycleCLIOptionsTests {
    @Test
    func parsesCompleteDryRunContractDeterministically() throws {
        let command = try CLICommand.parse(arguments: [
            "up",
            "/tmp/hostwright.yaml",
            "--service", "web",
            "--service", "api",
            "--state-db", "/tmp/state.sqlite",
            "--dry-run",
            "--runtime-provider", "apple-cli",
            "--timeout", "45",
            "--parallelism", "8",
            "--output", "json"
        ])

        guard case .lifecycle(let options) = command else {
            Issue.record("Expected a lifecycle command.")
            return
        }
        #expect(options.command == .up)
        #expect(options.manifestPath == "/tmp/hostwright.yaml")
        #expect(options.serviceNames == ["api", "web"])
        #expect(options.stateDatabasePath == "/tmp/state.sqlite")
        #expect(options.dryRun)
        #expect(options.confirmationPlanSHA256 == nil)
        #expect(options.runtimeProvider == .appleCLI)
        #expect(options.timeoutSeconds == 45)
        #expect(options.parallelism == 8)
        #expect(options.output == .json)
    }

    @Test
    func parsesExactConfirmationAndRunTarget() throws {
        let digest = String(repeating: "a", count: 64)
        let command = try CLICommand.parse(arguments: [
            "run", "--service", "job", "--confirm-plan", digest
        ])

        guard case .lifecycle(let options) = command else {
            Issue.record("Expected a lifecycle command.")
            return
        }
        #expect(options.command == .run)
        #expect(options.serviceNames == ["job"])
        #expect(options.confirmationPlanSHA256 == digest)
        #expect(!options.dryRun)
    }

    @Test
    func pinnedClusterLifecycleReadsAndVerifiesTheExactFileBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("hostwright.yaml")
        let text = "version: 3\r\nproject: proof\r\n"
        let approved = Data([0xef, 0xbb, 0xbf]) + Data(text.utf8)
        try approved.write(to: path)
        let digest = SHA256.hash(data: approved).map { String(format: "%02x", $0) }.joined()
        let arguments = ["down", path.path, "--cluster", "--dry-run", "--manifest-sha256", digest]
        guard case .lifecycle(let options) = try CLICommand.parse(arguments: arguments) else {
            Issue.record("Expected a cluster lifecycle command.")
            return
        }
        #expect(options.manifestSHA256 == digest)
        #expect(options.withOperationIdempotencyKeySHA256(digest).manifestSHA256 == digest)
        #expect(throws: CLIUsageError.self) { try CLICommand.parse(arguments: arguments + ["--manifest-sha256", digest]) }
        #expect(throws: CLIUsageError.self) { try CLICommand.parse(arguments: arguments.filter { $0 != "--cluster" }) }

        var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: "fixture")
        environment.runClusterLifecycle = { options, manifest, _, _ in
            #expect(options.manifestSHA256 == digest)
            #expect(manifest == text)
            return CLIRunResult(standardOutput: manifest)
        }
        #expect(try runLifecycleCommand(options, environment: environment).standardOutput == text)
        try Data(text.utf8).write(to: path)
        #expect(throws: HostwrightDiagnostic(code: .manifestValidationFailed,
                                             message: "Manifest bytes differ from the approved SHA-256.")) {
            try runLifecycleCommand(options, environment: environment)
        }
    }

    @Test(arguments: [
        ["up"],
        ["up", "--dry-run", "--confirm-plan", String(repeating: "a", count: 64)],
        ["up", "--confirm-plan", "not-a-digest"],
        ["up", "--dry-run", "--parallelism", "0"],
        ["up", "--dry-run", "--parallelism", "33"],
        ["up", "--dry-run", "--timeout", "0"],
        ["run", "--dry-run"],
        ["run", "--service", "../unsafe", "--dry-run"],
        ["run", "--service", "job", "--service", "job", "--dry-run"]
    ])
    func rejectsAmbiguousOrUnsafeMutationArguments(arguments: [String]) {
        #expect(throws: CLIUsageError.self) {
            try CLICommand.parse(arguments: arguments)
        }
    }
}
