import Darwin
import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightControlTransport
import HostwrightCore
import HostwrightDaemonCore
import HostwrightManifest
import HostwrightRuntime

private enum DesktopModelBoundary {
    static func safeCode(_ value: String?, fallback: String) -> String {
        guard let value,
            value.range(of: "^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$", options: .regularExpression) != nil
        else { return fallback }
        return value
    }

    static func redactedMessage(_ value: String?, fallback: String) -> String {
        let source = value ?? fallback
        let redacted = RuntimeRedactionPolicy.default
            .redact(source)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !redacted.isEmpty else { return fallback }
        return String(redacted.prefix(256))
    }
}

private struct DesktopLifecyclePlanWire: Decodable {
    let schemaVersion: Int
    let command: String
    let manifestSHA256: String
    let observationSHA256: String
    let planSHA256: String
    let projectName: String
    let nodes: [Node]

    struct Node: Decodable {
        let key: String
        let action: String
        let serviceName: String
        let resourceIdentifier: String
    }
}

private struct DesktopLifecycleResultWire: Decodable {
    let checkpoint: String
    let completedNodeKeys: [String]
    let groupID: String
    let kind: String
    let planSHA256: String
    let status: String
}

private struct DesktopLifecycleCLIResult {
    let standardOutput: String
    let standardError: String
    let exitCode: Int32
}

private struct DesktopCLIErrorWire: Decodable {
    let kind: String
    let code: String
    let message: String
    let exitCode: Int32
}

public struct DesktopControlAPIClient: Sendable {
    public let transport: any DesktopControlTransport
    let authorizationScope: @Sendable (
        CLICommand,
        [String]
    ) throws -> CLIControlAuthorizationScope

    public init(
        transport: any DesktopControlTransport,
        authorizationScope: @escaping @Sendable (
            CLICommand,
            [String]
        ) throws -> CLIControlAuthorizationScope = { command, arguments in
            try HostwrightCommandTransportEnvironment.live.authorizationScope(
                command,
                arguments
            )
        }
    ) {
        self.transport = transport
        self.authorizationScope = authorizationScope
    }

    public func daemonHealth() throws -> DesktopDaemonHealth {
        let route = try CLIControlRoute.classify(
            arguments: ["daemon", "status", "--output", "json"]
        )
        let request = makeRequest(
            operation: route.operation,
            body: route.requestBody(),
            timeoutMilliseconds: 30_000,
            prefix: "daemon"
        )
        let response = try transport.send(request)
        let result = try CLIControlResultContract.result(from: checkedResponse(response, for: request))
        guard result.exitCode == 0 else {
            throw DesktopControlFailure(
                code: "daemon.status.failed",
                message: DesktopModelBoundary.redactedMessage(
                    result.standardError,
                    fallback: "Daemon health is unavailable."
                )
            )
        }
        do {
            let lifecycle = try JSONDecoder().decode(
                DaemonLifecycleResult.self,
                from: Data(result.standardOutput.utf8)
            )
            return DesktopDaemonHealth(
                readiness: lifecycle.status.readiness.rawValue,
                reasonCode: lifecycle.status.reasonCode.rawValue,
                label: lifecycle.status.label,
                domain: lifecycle.status.domain,
                generation: lifecycle.status.generation,
                processID: lifecycle.status.processID
            )
        } catch {
            throw DesktopControlFailure(
                code: "daemon.status.invalidResponse",
                message: "The daemon returned an invalid health document."
            )
        }
    }

    public func projectStatus(manifestPath: String? = nil) throws -> DesktopProjectStatus {
        let request: ControlRequestEnvelope
        if let manifestPath {
            let path = try Self.validatedManifestPath(manifestPath)
            do {
                _ = try ManifestValidator.validated(
                    Self.validatedManifestText(for: path)
                )
            } catch let failure as DesktopControlFailure {
                throw failure
            } catch {
                throw DesktopControlFailure(
                    code: "manifest.invalid",
                    message: "The selected manifest is invalid."
                )
            }
            let unscopedRoute = try CLIControlRoute.classify(
                arguments: ["status", path, "--output", "json"]
            )
            let command = try CLICommand.parse(arguments: unscopedRoute.arguments)
            let scope: CLIControlAuthorizationScope
            do {
                scope = try authorizationScope(
                    command,
                    unscopedRoute.arguments
                )
            } catch {
                throw DesktopControlFailure(
                    code: "manifest.authorizationFailed",
                    message: "The selected manifest could not establish an authorized project scope."
                )
            }
            let route = unscopedRoute.withAuthorizationScope(scope)
            request = makeRequest(
                operation: route.operation,
                body: route.requestBody(),
                timeoutMilliseconds: ControlPlaneContract.maximumUnaryDeadlineMilliseconds,
                prefix: "status"
            )
        } else {
            request = makeRequest(
                operation: "status",
                timeoutMilliseconds: ControlPlaneContract.maximumUnaryDeadlineMilliseconds,
                prefix: "status"
            )
        }
        let response = try transport.send(request)
        let checked = try checkedResponse(response, for: request)
        let result: ControlPlaneJSONValue
        if manifestPath != nil {
            let cliResult = try CLIControlResultContract.result(from: checked)
            guard cliResult.exitCode == 0 else {
                throw DesktopControlFailure(
                    code: "status.requestFailed",
                    message: DesktopModelBoundary.redactedMessage(
                        cliResult.standardError,
                        fallback: "The selected manifest status request failed safely."
                    )
                )
            }
            do {
                result = try JSONDecoder().decode(
                    ControlPlaneJSONValue.self,
                    from: Data(cliResult.standardOutput.utf8)
                )
            } catch {
                throw DesktopControlFailure(
                    code: "status.invalidResponse",
                    message: "The daemon returned an invalid selected-manifest status document."
                )
            }
        } else {
            result = try checkedResult(checked)
        }
        do {
            let payload = try decode(StatusPayload.self, from: result)
            guard let projectName = payload.project, !projectName.isEmpty,
                payload.manifest.valid, payload.manifest.exists
            else {
                throw DesktopControlFailure(
                    code: "status.invalidResponse",
                    message: "The daemon returned an incomplete project status."
                )
            }
            if let manifestPath, payload.manifest.path != manifestPath {
                throw DesktopControlFailure(
                    code: "status.manifestMismatch",
                    message: "The daemon returned status for a different manifest."
                )
            }
            let services = payload.services.map { service in
                let observed = service.observed ?? service.instances?.first
                return DesktopServiceStatus(
                    id: service.name,
                    desiredImage: service.desiredImage,
                    resourceIdentifier: observed?.resourceIdentifier,
                    observedImage: observed?.image,
                    lifecycle: observed?.lifecycle,
                    health: observed?.health
                )
            }
            return DesktopProjectStatus(
                id: "project-\(projectName)",
                name: projectName,
                manifestPath: payload.manifest.path,
                manifestIsValid: payload.manifest.valid && payload.manifest.exists,
                services: services,
                planHash: payload.planHash
            )
        } catch let failure as DesktopControlFailure {
            throw failure
        } catch {
            throw DesktopControlFailure(
                code: "status.invalidResponse",
                message: "The daemon returned an invalid project status."
            )
        }
    }

    private static func validatedManifestPath(_ path: String) throws -> String {
        guard path.hasPrefix("/"), path.utf8.count <= 4_096,
              URL(fileURLWithPath: path).standardizedFileURL.path == path else {
            throw DesktopControlFailure(
                code: "manifest.invalidPath",
                message: "Choose an absolute local manifest path."
            )
        }
        return path
    }

    private static func validatedManifestText(for path: String) throws -> String {
        let descriptor = Darwin.open(
            path,
            O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
        )
        guard descriptor >= 0 else {
            throw DesktopControlFailure(
                code: "manifest.unreadable",
                message: "The selected manifest could not be read."
            )
        }
        defer { _ = Darwin.close(descriptor) }

        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
              opened.st_mode & S_IFMT == S_IFREG,
              opened.st_size >= 0 else {
            throw DesktopControlFailure(
                code: "manifest.unsafeFile",
                message: "The selected manifest must be a regular local file."
            )
        }

        let maximumBytes = ManifestParser.maximumUTF8Bytes
        var data = Data()
        let initialCapacity = opened.st_size > Int64(maximumBytes + 1)
            ? maximumBytes + 1
            : Int(opened.st_size)
        data.reserveCapacity(initialCapacity)
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while data.count <= maximumBytes {
            let remaining = maximumBytes + 1 - data.count
            let count = Darwin.read(descriptor, &buffer, min(buffer.count, remaining))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else {
                throw DesktopControlFailure(
                    code: "manifest.unreadable",
                    message: "The selected manifest could not be read."
                )
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }

        guard data.count <= maximumBytes else {
            throw DesktopControlFailure(
                code: "manifest.tooLarge",
                message: "The selected manifest exceeds the supported size."
            )
        }

        var final = stat()
        guard fstat(descriptor, &final) == 0,
              final.st_mode & S_IFMT == S_IFREG,
              final.st_dev == opened.st_dev,
              final.st_ino == opened.st_ino,
              final.st_size == opened.st_size,
              final.st_size == data.count,
              final.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec,
              final.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
              final.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec else {
            throw DesktopControlFailure(
                code: "manifest.changedDuringRead",
                message: "The selected manifest changed while it was being read."
            )
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw DesktopControlFailure(
                code: "manifest.invalidUTF8",
                message: "The selected manifest must be valid UTF-8 text."
            )
        }
        return text
    }

    public func connectSession() throws -> any DesktopControlSession {
        try transport.connectSession()
    }

    public func logStreamRequest(
        manifestPath: String,
        serviceName: String,
        tail: Int
    ) throws -> ControlStreamOpenRequest {
        let path = try Self.validatedManifestPath(manifestPath)
        let arguments = ["logs", serviceName, path, "--tail", String(tail)]
        let command = try CLICommand.parse(arguments: arguments)
        let scope = try authorizationScope(command, arguments)
        guard let target = scope.resourceIdentifier,
              HostwrightResourceUUID.isValid(target) else {
            throw DesktopControlFailure(
                code: "logs.unavailable",
                message: "The selected service has no authorized runtime resource for logs."
            )
        }
        return ControlStreamOpenRequest(
            source: .logs,
            target: target,
            filter: .object([
                "manifestPath": .string(path),
                "serviceName": .string(serviceName),
                "tail": .integer(Int64(tail)),
            ])
        )
    }

    public func lifecyclePreview(
        action: DesktopLifecycleAction,
        manifestPath: String,
        authorizationProjectID: String,
        cancellation: PersistentControlRequestCancellation
    ) throws -> DesktopLifecyclePlanReview {
        let result = try lifecycleCLIResult(
            arguments: [action.rawValue, manifestPath, "--dry-run", "--output", "json"],
            authorizationProjectID: authorizationProjectID,
            cancellation: cancellation,
            prefix: "lifecycle-preview"
        )
        let wire: DesktopLifecyclePlanWire
        do {
            wire = try JSONDecoder().decode(
                DesktopLifecyclePlanWire.self,
                from: Data(result.standardOutput.utf8)
            )
        } catch {
            throw DesktopControlFailure(
                code: "lifecycle.invalidPlan",
                message: "The daemon returned an invalid lifecycle plan."
            )
        }
        guard wire.schemaVersion == 1,
              wire.command == action.rawValue,
              wire.nodes.count <= 1_024,
              Self.isSHA256(wire.manifestSHA256),
              Self.isSHA256(wire.observationSHA256),
              Self.isSHA256(wire.planSHA256),
              !wire.projectName.isEmpty,
              wire.projectName.utf8.count <= 128,
              URL(fileURLWithPath: manifestPath).standardizedFileURL.path == manifestPath else {
            throw DesktopControlFailure(
                code: "lifecycle.invalidPlan",
                message: "The daemon returned an invalid lifecycle plan."
            )
        }
        return DesktopLifecyclePlanReview(
            action: action,
            manifestPath: manifestPath,
            manifestSHA256: wire.manifestSHA256,
            observationSHA256: wire.observationSHA256,
            planSHA256: wire.planSHA256,
            projectName: wire.projectName,
            nodes: wire.nodes.map {
                DesktopLifecyclePlanNode(
                    key: $0.key,
                    action: $0.action,
                    serviceName: $0.serviceName,
                    resourceIdentifier: $0.resourceIdentifier
                )
            }
        )
    }

    public func executeLifecycle(
        plan: DesktopLifecyclePlanReview,
        authorizationProjectID: String,
        cancellation: PersistentControlRequestCancellation
    ) throws -> DesktopLifecycleExecutionResult {
        let result = try lifecycleCLIResult(
            arguments: [
                plan.action.rawValue,
                plan.manifestPath,
                "--confirm-plan", plan.planSHA256,
                "--output", "json",
            ],
            authorizationProjectID: authorizationProjectID,
            cancellation: cancellation,
            prefix: "lifecycle-execute"
        )
        let wire: DesktopLifecycleResultWire
        do {
            wire = try JSONDecoder().decode(
                DesktopLifecycleResultWire.self,
                from: Data(result.standardOutput.utf8)
            )
        } catch {
            throw DesktopControlFailure(
                code: "lifecycle.invalidResult",
                message: "The daemon returned an invalid lifecycle result."
            )
        }
        guard wire.kind == "lifecycle-result",
              wire.status == "succeeded",
              wire.checkpoint == "verified",
              wire.planSHA256 == plan.planSHA256,
              Self.isUUID(wire.groupID),
              wire.completedNodeKeys.count <= 1_024 else {
            throw DesktopControlFailure(
                code: "lifecycle.invalidResult",
                message: "The daemon returned an invalid lifecycle result."
            )
        }
        return DesktopLifecycleExecutionResult(
            action: plan.action,
            groupID: wire.groupID,
            planSHA256: wire.planSHA256,
            completedNodeKeys: wire.completedNodeKeys
        )
    }

    private func lifecycleCLIResult(
        arguments: [String],
        authorizationProjectID: String,
        cancellation: PersistentControlRequestCancellation,
        prefix: String
    ) throws -> DesktopLifecycleCLIResult {
        let route = try CLIControlRoute.classify(arguments: arguments)
            .withAuthorizationScope(.init(
                projectIdentifier: authorizationProjectID,
                resourceIdentifier: nil
            ))
        guard route.transport == .persistentControlAPI else {
            throw DesktopControlFailure(
                code: "lifecycle.invalidRoute",
                message: "The lifecycle action is unavailable through the local control endpoint."
            )
        }
        let request = makeRequest(
            operation: route.operation,
            body: route.requestBody(),
            timeoutMilliseconds: ControlPlaneContract.maximumUnaryDeadlineMilliseconds,
            prefix: prefix,
            mutating: route.mutating
        )
        let response = try transport.send(request, cancellation: cancellation)
        let result = try CLIControlResultContract.result(
            from: checkedResponse(response, for: request)
        )
        guard result.exitCode == 0 else {
            throw DesktopControlFailure(
                code: "lifecycle.requestFailed",
                message: DesktopModelBoundary.redactedMessage(
                    result.standardError,
                    fallback: "The lifecycle request failed safely."
                )
            )
        }
        return DesktopLifecycleCLIResult(
            standardOutput: result.standardOutput,
            standardError: result.standardError,
            exitCode: result.exitCode
        )
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
    }

    private static func isUUID(_ value: String) -> Bool {
        value.range(
            of: "^[a-f0-9]{8}-[a-f0-9]{4}-[1-8][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$",
            options: .regularExpression
        ) != nil
    }

    func checkedResponse(
        _ response: ControlResponseEnvelope,
        for request: ControlRequestEnvelope
    ) throws -> ControlResponseEnvelope {
        guard response.requestID == request.requestID else {
            throw DesktopControlFailure(
                code: "control.invalidResponse",
                message: "The control response did not match its request."
            )
        }
        do {
            try response.validate()
        } catch {
            throw DesktopControlFailure(
                code: "control.invalidResponse",
                message: "The control response failed protocol validation."
            )
        }
        guard response.status == .completed else {
            let error = response.error
            var code = error?.code
            let message: String?
            if error?.code == "cliExitNonZero",
               let result = try? CLIControlResultContract.result(from: response) {
                if let diagnostic = try? JSONDecoder().decode(
                    DesktopCLIErrorWire.self, from: Data(result.standardError.utf8)
                ), diagnostic.kind == "error", diagnostic.exitCode == result.exitCode {
                    code = diagnostic.code
                    message = diagnostic.code == HostwrightErrorCode.confirmationMismatch.rawValue
                        ? "The reviewed plan is out of date. Review a fresh plan before confirming."
                        : diagnostic.message
                } else {
                    message = result.standardError
                }
            } else {
                message = error?.message
            }
            throw DesktopControlFailure(
                code: DesktopModelBoundary.safeCode(
                    code,
                    fallback: "control.requestFailed"
                ),
                message: DesktopModelBoundary.redactedMessage(
                    message,
                    fallback: "The control request did not complete."
                )
            )
        }
        return response
    }

    private func checkedResult(_ response: ControlResponseEnvelope) throws -> ControlPlaneJSONValue {
        guard let result = response.result else {
            throw DesktopControlFailure(
                code: "control.emptyResult",
                message: "The control request returned no result."
            )
        }
        return result
    }

    func makeRequest(
        operation: String,
        body: ControlPlaneJSONValue? = nil,
        timeoutMilliseconds: Int,
        prefix: String,
        mutating: Bool = false
    ) -> ControlRequestEnvelope {
        let requestID = "desktop-\(prefix)-\(UUID().uuidString.lowercased())"
        return ControlRequestEnvelope(
            requestID: requestID,
            operation: operation,
            timeoutMilliseconds: timeoutMilliseconds,
            idempotencyKey: mutating ? requestID : nil,
            body: body
        )
    }

    private func decode<T: Decodable>(
        _ type: T.Type,
        from value: ControlPlaneJSONValue
    ) throws -> T {
        try JSONDecoder().decode(
            type,
            from: ControlPlaneCanonicalJSON.encode(value)
        )
    }
}

private struct StatusPayload: Decodable {
    let manifest: Manifest
    let project: String?
    let planHash: String?
    let services: [Service]

    struct Manifest: Decodable {
        let path: String
        let valid: Bool
        let exists: Bool
    }

    struct Service: Decodable {
        let name: String
        let desiredImage: String?
        let observed: Observed?
        let instances: [Observed]?
    }

    struct Observed: Decodable {
        let resourceIdentifier: String
        let image: String?
        let lifecycle: String
        let health: String
    }
}
