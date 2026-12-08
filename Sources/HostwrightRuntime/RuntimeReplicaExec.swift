import Foundation
import Synchronization

package struct RuntimeReplicaExecResult: Codable, Equatable, Sendable {
    package static let maximumOutputBytes = 32 * 1_024

    package let exitCode: Int32
    package let standardOutput: String
    package let standardError: String
    package let truncated: Bool

    package init(exitCode: Int32, standardOutput: String, standardError: String, truncated: Bool) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.truncated = truncated
    }

    package func validate() throws {
        guard (0...255).contains(exitCode), standardOutput.utf8.count + standardError.utf8.count <= Self.maximumOutputBytes,
              RuntimeRedactionPolicy.default.redact(standardOutput) == standardOutput,
              RuntimeRedactionPolicy.default.redact(standardError) == standardError else {
            throw RuntimeInteractiveError.invalidStreamFrame
        }
    }
}

extension AppleContainerInteractiveExecutor {
    package static let replicaExecTimeoutMilliseconds = 15_000

    package static func validateReplicaExecArguments(_ arguments: [String]) throws {
        guard (1...128).contains(arguments.count), arguments.first?.isEmpty == false,
              arguments.allSatisfy({ !$0.contains("\0") && !$0.contains("\r") && !$0.contains("\n") }),
              arguments.reduce(0, { $0 + $1.utf8.count }) <= 16 * 1_024 else {
            throw RuntimeInteractiveError.invalidProcessArguments
        }
    }

    package func executeReplicaCommand(
        resourceIdentifier: String, arguments: [String], capability: RuntimeCapabilitySnapshot,
        authorize: () throws -> Void
    ) async throws -> RuntimeReplicaExecResult {
        try Self.validateReplicaExecArguments(arguments)
        guard capability.descriptor.providerID == .appleContainerCLI else {
            throw RuntimeInteractiveError.capabilityUnavailable(operation: .exec,
                reason: "The assigned runtime does not support remote exec.")
        }
        try RuntimeInteractiveCapabilityContract(snapshot: capability).require(.exec)
        let invocation = try AppleContainerInteractiveInvocation(operation: .exec(resourceIdentifier: resourceIdentifier,
            arguments: arguments, interactive: false, tty: false, workingDirectory: nil))
        guard let executable = try executableResolver.resolveExecutable(named: AppleContainerCommand.executableName) else {
            throw RuntimeInteractiveError.capabilityUnavailable(operation: .exec, reason: "Apple container CLI is unavailable.")
        }
        let request = RuntimeInteractiveProcessRequest(executablePath: executable.path, arguments: invocation.arguments,
            interactive: false, tty: false, timeoutMilliseconds: Self.replicaExecTimeoutMilliseconds)
        let control = RuntimeInteractiveProcessControl()
        control.finishInput()
        let capture = Mutex(ReplicaExecCapture())
        try Task.checkCancellation()
        try authorize()
        let exitCode: Int32
        do {
            exitCode = try await processRunner.run(request, control: control) { chunk in
                capture.withLock { $0.append(chunk) }
            }.exitStatus
        } catch RuntimeInteractiveError.processFailed(let status, _) {
            exitCode = status
        }
        try Task.checkCancellation()
        try authorize()
        return capture.withLock { $0.result(exitCode: exitCode) }
    }
}

private struct ReplicaExecCapture {
    private var stdout = Data()
    private var stderr = Data()
    private var truncated = false

    mutating func append(_ chunk: RuntimeRawStreamChunk) {
        let remaining = RuntimeReplicaExecResult.maximumOutputBytes - stdout.count - stderr.count
        let bounded = chunk.data.prefix(remaining)
        switch chunk.stream {
        case .standardOutput: stdout.append(bounded)
        case .standardError: stderr.append(bounded)
        case .control: return
        }
        truncated = truncated || bounded.count < chunk.data.count
    }

    func result(exitCode: Int32) -> RuntimeReplicaExecResult {
        let redactedOutput = RuntimeRedactionPolicy.default.redact(String(decoding: stdout, as: UTF8.self))
        let redactedError = RuntimeRedactionPolicy.default.redact(String(decoding: stderr, as: UTF8.self))
        let out = bounded(redactedOutput, limit: RuntimeReplicaExecResult.maximumOutputBytes)
        let err = bounded(redactedError, limit: RuntimeReplicaExecResult.maximumOutputBytes - out.utf8.count)
        return .init(exitCode: exitCode, standardOutput: out, standardError: err,
            truncated: truncated || out != redactedOutput || err != redactedError)
    }

    private func bounded(_ text: String, limit: Int) -> String {
        var end = text.utf8.index(text.startIndex, offsetBy: min(limit, text.utf8.count))
        while end < text.endIndex && text.utf8[end] & 0b1100_0000 == 0b1000_0000 {
            text.utf8.formIndex(before: &end)
        }
        return String(decoding: text.utf8[..<end], as: UTF8.self)
    }
}
