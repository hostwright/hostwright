import Darwin
import Foundation
import Security
import XCTest
@testable import HostwrightCore
@testable import HostwrightRuntime

final class ContainerizationHelperClientTests: XCTestCase {
    private let resourceUUID = "11111111-1111-4111-8111-111111111111"
    private let projectUUID = "22222222-2222-4222-8222-222222222222"
    private let fencingToken = "33333333-3333-4333-8333-333333333333"

    func testSDKObservationRetainsActualAllocationAndDoesNotFillUnavailableEvidenceFromDesiredLimits() async throws {
        for lifecycle: RuntimeInventoryLifecycleState in [.created, .running, .stopped] {
            for allocation: RuntimeInventoryAllocation? in [RuntimeInventoryAllocation(cpuCount: 2, memoryBytes: 805_306_368), nil] {
                let fixture = try ClientFixture()
                let capability = snapshot()
                let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
                let context = mutationContext(digest: capability.canonicalSHA256)
                let labels = try RuntimeManagedResourceIdentity.labels(for: identity, context: context)
                let ownership = try XCTUnwrap(RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization))
                let container = RuntimeInventoryContainer(
                    runtimeID: "88888888-8888-4888-8888-888888888888", name: identity.managedResourceIdentifier,
                    imageReference: "example.local/demo:latest", lifecycle: lifecycle,
                    health: RuntimeInventoryHealth(availability: .unsupported),
                    labels: labels.map { RuntimeInventoryLabel(key: $0.key, value: $0.value) }, ownership: ownership,
                    initConfiguration: RuntimeInventoryInitConfiguration(executable: "/bin/demo", arguments: [], environment: []),
                    ports: [], mounts: [], networks: [], allocation: allocation, services: []
                )
                let source = try RuntimeInventoryBuilder.build(machine: inventory().machine, containers: [container], images: [], networks: [], volumes: [])
                let helper = ScriptedHelper(snapshot: capability, observationInventory: source)
                let adapter = AppleContainerizationRuntimeAdapter(client: directClient(fixture: fixture, helper: helper))
                let desired = DesiredRuntimeState(projectName: "demo",
                    services: [DesiredRuntimeService(identity: identity, image: "example.local/demo:latest", cpuCount: 1, memoryBytes: 536_870_912)],
                    ownedResourceHints: [RuntimeOwnedResourceHint(resourceIdentifier: identity.managedResourceIdentifier,
                        identity: identity, identityVersion: RuntimeManagedResourceIdentity.currentVersion, ownership: ownership)])
                let observed = try await adapter.observe(desiredState: desired)
                let service = try XCTUnwrap(observed.services.first)
                XCTAssertEqual(service.allocation, allocation)
                XCTAssertEqual(service.resourceIdentifier, identity.managedResourceIdentifier)
                XCTAssertEqual(service.lifecycleState, lifecycle == .running ? .running : lifecycle == .created ? .created : .stopped)
                let rawInventory = try await adapter.inventory()
                XCTAssertEqual(rawInventory.containers.first?.runtimeID, "88888888-8888-4888-8888-888888888888")
                XCTAssertEqual(service.image, "example.local/demo:latest")
            }
        }
    }

    func testSDKObservationRejectsForgedNameOrOwnershipInsteadOfReportingAbsence() async throws {
        for mismatch in ["name", "missing-name", "uuid", "project", "resource-generation", "project-generation", "provider-generation", "provider", "fence", "missing-ownership", "labels", "conflicting-hint", "conflicting-runtime-hint", "missing-native-ownership", "cross-project"] {
            let lifecycle = RuntimeInventoryLifecycleState.running
            let allocation = RuntimeInventoryAllocation(cpuCount: 2, memoryBytes: 805_306_368)
            let fixture = try ClientFixture()
            let capability = snapshot()
            let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
            let context = mutationContext(digest: capability.canonicalSHA256)
            let labels = try RuntimeManagedResourceIdentity.labels(for: identity, context: context)
            let ownership = try XCTUnwrap(RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization))
            let expected = RuntimeInventoryOwnershipEvidence(
                resourceUUID: mismatch == "uuid" ? "99999999-9999-4999-8999-999999999999" : ownership.resourceUUID,
                projectUUID: mismatch == "project" ? "99999999-9999-4999-8999-999999999999" : ownership.projectUUID,
                resourceGeneration: ownership.resourceGeneration + (mismatch == "resource-generation" ? 1 : 0),
                projectGeneration: ownership.projectGeneration + (mismatch == "project-generation" ? 1 : 0),
                providerID: mismatch == "provider" ? .appleContainerCLI : ownership.providerID,
                providerGeneration: ownership.providerGeneration + (mismatch == "provider-generation" ? 1 : 0),
                fencingToken: mismatch == "fence" ? "99999999-9999-4999-8999-999999999999" : ownership.fencingToken)
            let container = RuntimeInventoryContainer(
                runtimeID: "88888888-8888-4888-8888-888888888888", name: mismatch == "name" ? "foreign" : mismatch == "missing-name" ? "" : identity.managedResourceIdentifier,
                imageReference: "example.local/demo:latest", lifecycle: lifecycle,
                health: RuntimeInventoryHealth(availability: .unsupported),
                labels: mismatch == "labels" ? [] : labels.map { RuntimeInventoryLabel(key: $0.key, value: $0.value) }, ownership: mismatch == "missing-native-ownership" ? nil : ownership,
                initConfiguration: RuntimeInventoryInitConfiguration(executable: "/bin/demo", arguments: [], environment: []),
                ports: [], mounts: [], networks: [], allocation: allocation, services: []
            )
            if ["missing-name", "labels", "missing-native-ownership"].contains(mismatch) {
                XCTAssertThrowsError(try RuntimeInventoryBuilder.build(machine: inventory().machine, containers: [container], images: [], networks: [], volumes: [])) { error in
                    XCTAssertEqual(error as? RuntimeInventoryError,
                        mismatch == "missing-name" ? .malformedRecord : .invalidOwnershipEvidence)
                }
                continue
            }
            let source = try RuntimeInventoryBuilder.build(machine: inventory().machine, containers: [container], images: [], networks: [], volumes: [])
            let helper = ScriptedHelper(snapshot: capability, observationInventory: source)
            let adapter = AppleContainerizationRuntimeAdapter(client: directClient(fixture: fixture, helper: helper))
            var hints = [RuntimeOwnedResourceHint(resourceIdentifier: identity.managedResourceIdentifier,
                identity: mismatch == "cross-project" ? RuntimeServiceIdentity(projectName: "foreign", serviceName: "api") : identity, identityVersion: RuntimeManagedResourceIdentity.currentVersion,
                ownership: mismatch == "missing-ownership" ? nil : expected)]
            if mismatch == "conflicting-hint" || mismatch == "conflicting-runtime-hint" {
                hints.append(RuntimeOwnedResourceHint(resourceIdentifier: mismatch == "conflicting-runtime-hint" ? "88888888-8888-4888-8888-888888888888" : "foreign", identity: identity,
                    identityVersion: RuntimeManagedResourceIdentity.currentVersion, ownership: ownership))
            }
            let desired = DesiredRuntimeState(projectName: "demo",
                services: [DesiredRuntimeService(identity: identity, image: "example.local/demo:latest", cpuCount: 1, memoryBytes: 536_870_912)],
                ownedResourceHints: hints)
            do {
                _ = try await adapter.observe(desiredState: desired)
                XCTFail("Expected malformed exact-owned inventory to fail: \(mismatch)")
            } catch {
                guard case RuntimeAdapterError.outputParseFailed = error else {
                    return XCTFail("Unexpected rejection: \(error)")
                }
            }
        }
    }

    func testInstalledHelperConfigurationPreservesDefaultPrivatePaths() throws {
        let configuration = try ContainerizationHelperClientConfiguration.installed(
            hostExecutableURL: URL(fileURLWithPath: "/tmp/bin/hostwright"),
            homeDirectoryURL: URL(fileURLWithPath: "/tmp/hw", isDirectory: true),
            environment: [:]
        )
        XCTAssertEqual(configuration.executableURL.path, "/tmp/bin/hostwright-containerization-helper")
        XCTAssertEqual(configuration.configurationURL.path, "/tmp/hw/Library/Application Support/Hostwright/config/containerization-helper.json")
        XCTAssertEqual(configuration.runtimeDirectoryURL.path, "/tmp/hw/Library/Application Support/Hostwright/run/helper")
        XCTAssertEqual(configuration.socketURL.path, configuration.runtimeDirectoryURL.appendingPathComponent(ContainerizationHelperClientConfiguration.socketName).path)
    }

    func testInstalledHelperConfigurationUsesResolvedPrivatePathOverrides() throws {
        let environment = [
            HostwrightLocalPathResolver.applicationSupportOverride: "/tmp/hw-isolated/support",
            HostwrightLocalPathResolver.cacheOverride: "/tmp/hw-isolated/cache",
            HostwrightLocalPathResolver.logOverride: "/tmp/hw-isolated/log",
            HostwrightLocalPathResolver.stateDatabaseOverride: "/tmp/hw-isolated/state.sqlite"
        ]
        let configuration = try ContainerizationHelperClientConfiguration.installed(
            hostExecutableURL: URL(fileURLWithPath: "/tmp/bin/hostwright"),
            homeDirectoryURL: URL(fileURLWithPath: "/tmp/hw", isDirectory: true),
            environment: environment
        )
        XCTAssertEqual(configuration.configurationURL.path, "/tmp/hw-isolated/support/config/containerization-helper.json")
        XCTAssertEqual(configuration.runtimeDirectoryURL.path, "/tmp/hw-isolated/support/run/helper")
        XCTAssertEqual(configuration.executableURL.path, "/tmp/bin/hostwright-containerization-helper")
    }

    func testInstalledHelperConfigurationRejectsInvalidPrivatePathOverride() {
        for key in [HostwrightLocalPathResolver.applicationSupportOverride, HostwrightLocalPathResolver.cacheOverride,
                    HostwrightLocalPathResolver.logOverride, HostwrightLocalPathResolver.stateDatabaseOverride] {
            XCTAssertThrowsError(try ContainerizationHelperClientConfiguration.installed(
                hostExecutableURL: URL(fileURLWithPath: "/tmp/bin/hostwright"),
                homeDirectoryURL: URL(fileURLWithPath: "/tmp/hw", isDirectory: true),
                environment: [key: "relative/path"]
            ))
        }
    }

    func testActivationAuthorityExpiresDuringHelperImageAndNegotiationPreparation() async throws {
        let checkpoints: [(PlannedRuntimeActionKind, ContainerizationHelperOperation)] = [
            (.create, .localImageEvidence), (.start, .negotiate), (.restart, .negotiate),
            (.start, .observe), (.restart, .observe)
        ]
        for (kind, delayedOperation) in checkpoints {
            let fixture = try ClientFixture()
            let capability = snapshot()
            let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
            let context = mutationContext(digest: capability.canonicalSHA256)
            let labels = try RuntimeManagedResourceIdentity.labels(for: identity, context: context)
            let ownership = try XCTUnwrap(RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization))
            let native = RuntimeInventoryContainer(runtimeID: "88888888-8888-4888-8888-888888888888", name: identity.managedResourceIdentifier,
                imageReference: "example.local/demo:latest", lifecycle: kind == .start ? .stopped : .running,
                health: .init(availability: .unsupported), labels: labels.map { .init(key: $0.key, value: $0.value) }, ownership: ownership,
                initConfiguration: .init(executable: "/bin/demo", arguments: [], environment: []), ports: [], mounts: [], networks: [],
                allocation: .init(cpuCount: 1, memoryBytes: 536_870_912), services: [])
            let actualInventory = try RuntimeInventoryBuilder.build(machine: inventory().machine, containers: [native], images: [], networks: [], volumes: [])
            let helper = ScriptedHelper(snapshot: capability, observationInventory: kind == .create ? nil : actualInventory)
            let gate = ActivationAuthorityTestGate()
            let client = ContainerizationHelperClient(
                configuration: fixture.configuration,
                launcher: inertLauncher,
                transport: ContainerizationHelperClientTransport { frame, _, _, _ in
                    let response = try await helper.exchange(frame: frame, peerProcessID: 7)
                    let payload = try ContainerizationHelperFraming.decodeSingleFrame(frame)
                    let request = try JSONDecoder().decode(ActivationPreparationEnvelope.self, from: payload)
                    if request.operation == delayedOperation {
                        try await Task.sleep(for: .milliseconds(10))
                        gate.deny()
                    }
                    return response
                }
            )
            let adapter = AppleContainerizationRuntimeAdapter(client: client)
            let action = PlannedRuntimeAction(
                kind: kind, identity: identity, resourceIdentifier: identity.managedResourceIdentifier,
                isDestructive: kind == .restart, summary: kind.rawValue,
                desiredService: DesiredRuntimeService(identity: identity, image: "example.local/demo:latest", cpuCount: 1, memoryBytes: 536_870_912)
            )
            let confirmation = RuntimeMutationConfirmation(
                confirmed: true, reason: "Confirmed lifecycle", planHash: String(repeating: "a", count: 64),
                context: context
            )
            do {
                _ = try await RuntimeActivationAuthority.$validator.withValue({ try gate.validate() }) {
                    try RuntimeActivationAuthority.validate()
                    return try await adapter.execute(action, confirmation: confirmation)
                }
                XCTFail("Expired provider authority must reject \(kind) after \(delayedOperation).")
            } catch let error as RuntimeActivationAuthorityRejection {
                XCTAssertTrue(error.diagnostic.contains("Admission expired"))
            }
            let mutations = await helper.mutationOperationIDs()
            XCTAssertTrue(mutations.isEmpty, "No activating helper RPC may be sent after authority expires.")
            let operations = await helper.operations()
            XCTAssertEqual(operations, kind == .create ? [.negotiate, .localImageEvidence] : [.negotiate, .observe])
            XCTAssertNoThrow(try RuntimeActivationAuthority.validate())
        }
    }

    func testLiveCodeValidationUsesSecurityFrameworkSupportedFlags() throws {
        XCTAssertEqual(
            ContainerizationHelperLiveCodeValidation.flags.rawValue,
            kSecCSStrictValidate
        )

        var code: SecCode?
        XCTAssertEqual(SecCodeCopySelf([], &code), errSecSuccess)
        let liveCode = try XCTUnwrap(code)
        XCTAssertEqual(
            SecCodeCheckValidity(
                liveCode,
                ContainerizationHelperLiveCodeValidation.flags,
                nil
            ),
            errSecSuccess
        )
    }

    func testHelperCodeRequirementSourceIsCanonicalAndParseable() {
        let source = ContainerizationHelperPeerIdentityPolicy.codeRequirementSource(
            identifier: ContainerizationHelperPeerIdentityPolicy.expectedCodeIdentifier
        )
        XCTAssertEqual(
            source,
            #"identifier "hostwright-containerization-helper" and anchor apple generic and certificate leaf[subject.OU] = "993YC3JY4Q""#
        )
        XCTAssertEqual(
            ContainerizationHelperPeerIdentityPolicy.expectedDesignatedRequirement,
            source
        )
        XCTAssertFalse(source.contains(#"\""#))

        var requirement: SecRequirement?
        XCTAssertEqual(
            SecRequirementCreateWithString(source as CFString, [], &requirement),
            errSecSuccess
        )
        XCTAssertNotNil(requirement)
    }

    func testHelperSignedCodeIdentityMatchesOnlyQualifiedIdentifierAndTeam() {
        XCTAssertTrue(
            ContainerizationHelperPeerIdentityPolicy.matchesSignedCode(
                identifier: "hostwright-containerization-helper",
                teamIdentifier: "993YC3JY4Q"
            )
        )
        XCTAssertFalse(
            ContainerizationHelperPeerIdentityPolicy.matchesSignedCode(
                identifier: "dev.hostwright.containerization-helper",
                teamIdentifier: "993YC3JY4Q"
            )
        )
        XCTAssertFalse(
            ContainerizationHelperPeerIdentityPolicy.matchesSignedCode(
                identifier: "hostwright-containerization-helper",
                teamIdentifier: "AAAAAAAAAA"
            )
        )
    }

    func testClientLaunchesHelperWithoutShellAndNegotiatesCanonicalProtocol() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let processState = LockedProcessState()
        let launcher = ContainerizationHelperProcessLauncher { configuration in
            XCTAssertEqual(configuration.executableURL, fixture.executableURL)
            XCTAssertEqual(configuration.configurationURL, fixture.configurationURL)
            processState.recordLaunch(processID: 41)
            return processState.lease(processID: 41)
        }
        let transport = ContainerizationHelperClientTransport { frame, socket, _, expectedPID in
            XCTAssertEqual(socket, fixture.runtimeDirectoryURL.appendingPathComponent(
                ContainerizationHelperClientConfiguration.socketName
            ))
            guard expectedPID == 41 else {
                throw ContainerizationHelperClientError.socketUnavailable
            }
            return try await helper.exchange(frame: frame, peerProcessID: 41)
        }
        let client = ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: launcher,
            transport: transport
        )

        let negotiated = try await client.negotiate()

        XCTAssertEqual(negotiated, snapshot())
        XCTAssertEqual(processState.launchCount, 1)
        let operations = await helper.operations()
        let digests = await helper.requestCapabilityDigests()
        let uniqueIDs = await helper.allRequestIDsWereUnique()
        XCTAssertEqual(operations, [.negotiate])
        XCTAssertEqual(digests, [String(repeating: "0", count: 64)])
        XCTAssertTrue(uniqueIDs)
    }

    func testExecProbeChecksInstanceAndRejectsMalformedArguments() async throws {
        let fixture = try ClientFixture()
        let capability = snapshot(supportsNativeProbes: true)
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
        let labels = try RuntimeManagedResourceIdentity.labels(for: identity, context: mutationContext(digest: capability.canonicalSHA256))
        let owner = try XCTUnwrap(RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization))
        let target = ContainerizationHelperInstancePayload(resourceIdentifier: identity.managedResourceIdentifier,
            runtimeInstanceUUID: UUID(), expectedOwnership: owner)
        let helper = ScriptedHelper(snapshot: capability)
        let client = directClient(fixture: fixture, helper: helper)
        func probe(_ arguments: [String]) async throws -> Int32 {
            try await client.probeExec(.init(target: target, arguments: arguments, timeoutSeconds: 2),
                                       expectedCapabilitySHA256: capability.canonicalSHA256)
        }
        do {
            _ = try await probe(["/bin/true", "invalid\u{0}"])
            XCTFail("The malformed request reached the helper.")
        } catch ContainerizationHelperClientError.invalidResponse {}
        let code = try await probe(["/bin/true"])
        XCTAssertEqual(code, 0)
        let operations = await helper.operations()
        XCTAssertEqual(operations, [.negotiate, .probeExec])
        do {
            _ = try await probe(["/bin/false"])
            XCTFail("The result identified a different native instance.")
        } catch ContainerizationHelperClientError.responseMismatch {}
    }

    func testClientRoutesExactTypedReadAndMutationSubset() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)
        let negotiated = try await client.negotiate()
        let observed = try await client.observe()
        let imageEvidence = try await client.localImageEvidence("example.local/demo:latest")
        let usage = try await client.resourceUsage("demo")
        let logs = try await client.logs("demo", lineLimit: 100)
        let expectedAuthoritativeInventory = try RuntimeInventoryBuilder.markRuntimeListAuthoritative(
            inventory(),
            source: .appleContainerizationRuntimeList
        )
        XCTAssertEqual(observed.authority, .appleContainerizationRuntimeList)
        XCTAssertTrue(observed.isAuthoritative)
        XCTAssertEqual(observed.semanticSHA256, expectedAuthoritativeInventory.semanticSHA256)
        XCTAssertEqual(
            imageEvidence.descriptorDigest,
            "sha256:\(String(repeating: "a", count: 64))"
        )
        XCTAssertEqual(usage.memoryUsageBytes, 2)
        XCTAssertEqual(logs, "bounded output")

        let context = mutationContext(digest: negotiated.canonicalSHA256)
        let image = ContainerizationHelperImageEvidence(
            reference: "example.local/demo:latest",
            descriptorDigest: "sha256:\(String(repeating: "a", count: 64))",
            variantDigest: "sha256:\(String(repeating: "b", count: 64))",
            architecture: "arm64",
            operatingSystem: "linux"
        )
        let create = try await client.create(
                ContainerizationHelperCreatePayload(
                    resourceIdentifier: "demo",
                    resourceUUID: resourceUUID,
                    projectUUID: projectUUID,
                    image: image,
                    command: ["/bin/demo"],
                    environment: [],
                    labels: [],
                    cpuCount: 1,
                    memoryBytes: 536_870_912
                ),
                context: context
            )
        XCTAssertEqual(create.lifecycle, .stopped)
        let payload = ContainerizationHelperMutationPayload(
            resourceIdentifier: "demo",
            resourceUUID: resourceUUID
        )
        let start = try await client.start(payload, context: context)
        let stop = try await client.stop(payload, context: context)
        let restart = try await client.restart(payload, context: context)
        let delete = try await client.delete(payload, context: context)
        XCTAssertEqual(start.lifecycle, .running)
        XCTAssertEqual(stop.lifecycle, .stopped)
        XCTAssertEqual(restart.lifecycle, .running)
        XCTAssertEqual(delete.lifecycle, .missing)

        let operations = await helper.operations()
        let digests = await helper.requestCapabilityDigests()
        let operationIDs = await helper.mutationOperationIDs()
        XCTAssertEqual(
            operations,
            [
                .negotiate, .observe, .localImageEvidence, .resourceUsage, .logs,
                .create, .start, .stop, .restart, .delete
            ]
        )
        XCTAssertTrue(digests.dropFirst().allSatisfy {
            $0 == negotiated.canonicalSHA256
        })
        XCTAssertEqual(operationIDs, Array(repeating: "operation-1", count: 5))
    }

    func testClientValidatesCursorBasedBoundedLogResponse() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)

        _ = try await client.negotiate()
        let chunk = try await client.logChunk(
            "demo",
            lineLimit: 20,
            cursor: 7,
            startAtEnd: false,
            maximumBytes: RuntimeStreamEnvelope.maximumChunkBytes
        )

        XCTAssertEqual(chunk.resourceIdentifier, "demo")
        XCTAssertEqual(chunk.text, "bounded output")
        XCTAssertEqual(chunk.cursorStart, 7)
        XCTAssertEqual(chunk.cursorEnd, 21)
        XCTAssertTrue(chunk.atCurrentEnd)
        let operations = await helper.operations()
        XCTAssertEqual(operations, [.negotiate, .logs])
    }

    func testClientRejectsMismatchedTruncatedAndOversizedResponses() async throws {
        let fixture = try ClientFixture()
        let validHelper = ScriptedHelper(snapshot: snapshot())
        let mismatched = ContainerizationHelperClientTransport { frame, _, _, _ in
            try await validHelper.exchange(
                frame: frame,
                peerProcessID: 7,
                responseRequestID: UUID()
            )
        }
        let mismatchClient = ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: inertLauncher,
            transport: mismatched
        )
        await XCTAssertThrowsErrorAsync(try await mismatchClient.negotiate()) {
            XCTAssertEqual($0 as? ContainerizationHelperClientError, .responseMismatch)
        }

        let truncatedClient = ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: inertLauncher,
            transport: ContainerizationHelperClientTransport { _, _, _, _ in
                ContainerizationHelperTransportResponse(
                    frame: Data([0, 0, 0, 10, 1]),
                    peerProcessID: 7
                )
            }
        )
        await XCTAssertThrowsErrorAsync(try await truncatedClient.negotiate()) {
            XCTAssertEqual($0 as? ContainerizationHelperClientError, .truncatedResponse)
        }

        let oversizedClient = ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: inertLauncher,
            transport: ContainerizationHelperClientTransport { _, _, _, _ in
                ContainerizationHelperTransportResponse(
                    frame: Data([0, 128, 0, 1]),
                    peerProcessID: 7
                )
            }
        )
        await XCTAssertThrowsErrorAsync(try await oversizedClient.negotiate()) {
            XCTAssertEqual($0 as? ContainerizationHelperClientError, .responseTooLarge)
        }
    }

    func testUnixTransportReadsBufferedFrameWhenPeerClosesAfterWrite() throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
        let reader = descriptors[0]
        let writer = descriptors[1]
        defer { Darwin.close(reader) }

        let payload = Data(#"{"status":"ok"}"#.utf8)
        let frame = try ContainerizationHelperFraming.frame(payload)
        let written = frame.withUnsafeBytes { bytes in
            Darwin.write(writer, bytes.baseAddress, bytes.count)
        }
        XCTAssertEqual(written, frame.count)
        XCTAssertEqual(Darwin.close(writer), 0)

        var readiness = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(Darwin.poll(&readiness, 1, 1_000), 1)
        XCTAssertNotEqual(readiness.revents & Int16(POLLIN), 0)
        XCTAssertNotEqual(readiness.revents & Int16(POLLHUP), 0)

        let received = try ContainerizationHelperUnixClient.readExact(
            reader,
            count: frame.count,
            deadline: Int64(Date().timeIntervalSince1970 * 1_000) + 1_000
        )
        XCTAssertEqual(received, frame)
    }

    func testRemoteErrorsAreTypedRedactedAndInvalidateStaleSnapshot() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        await helper.setFailure(
            operation: .observe,
            error: ContainerizationHelperErrorPayload(
                code: .capabilityMismatch,
                message: "authorization=top-secret"
            )
        )
        let client = directClient(fixture: fixture, helper: helper)
        _ = try await client.negotiate()

        await XCTAssertThrowsErrorAsync(try await client.observe()) { error in
            guard case .remote(let failure) = error as? ContainerizationHelperClientError else {
                return XCTFail("Expected normalized helper failure, got \(error).")
            }
            XCTAssertEqual(failure.category, .staleCapability)
            XCTAssertEqual(failure.retryDisposition, .safeAfterObservation)
            XCTAssertEqual(failure.recoveryDisposition, .reobserve)
            XCTAssertFalse(failure.diagnostic.contains("top-secret"))
        }
        await helper.setFailure(operation: .observe, error: nil)
        _ = try await client.observe()
        let finalOperations = await helper.operations()
        XCTAssertEqual(Array(finalOperations.suffix(2)), [.negotiate, .observe])
    }

    func testRuntimeAdapterPreservesNormalizedStaleAndFencingFailures() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let adapter = AppleContainerizationRuntimeAdapter(
            client: directClient(fixture: fixture, helper: helper)
        )
        _ = try await adapter.capabilitySnapshot()

        await helper.setFailure(
            operation: .observe,
            error: ContainerizationHelperErrorPayload(
                code: .capabilityMismatch,
                message: "authorization=stale-secret"
            )
        )
        await XCTAssertThrowsErrorAsync(try await adapter.inventory()) { error in
            guard case .normalizedFailure(let failure) = error as? RuntimeAdapterError else {
                return XCTFail("Expected a preserved normalized failure, got \(error).")
            }
            XCTAssertEqual(failure.category, .staleCapability)
            XCTAssertEqual(failure.retryDisposition, .safeAfterObservation)
            XCTAssertEqual(failure.recoveryDisposition, .reobserve)
            XCTAssertFalse(failure.diagnostic.contains("stale-secret"))
            XCTAssertEqual(
                RuntimeNormalizedFailure.normalize(
                    .normalizedFailure(failure),
                    providerID: "ignored",
                    providerVersion: "ignored",
                    operationID: "ignored"
                ),
                failure
            )
        }

        await helper.setFailure(
            operation: .observe,
            error: ContainerizationHelperErrorPayload(
                code: .conflict,
                message: "fencing token changed"
            )
        )
        await XCTAssertThrowsErrorAsync(try await adapter.inventory()) { error in
            guard case .normalizedFailure(let failure) = error as? RuntimeAdapterError else {
                return XCTFail("Expected a preserved normalized failure, got \(error).")
            }
            XCTAssertEqual(failure.category, .fencingConflict)
            XCTAssertEqual(failure.retryDisposition, .resumeFromCheckpoint)
            XCTAssertEqual(failure.recoveryDisposition, .resume)
        }
    }

    func testDeadHelperReconnectsOnceAndNeverDeletesAReplacementSocket() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let processState = LockedProcessState()
        let launcher = ContainerizationHelperProcessLauncher { _ in
            let pid = processState.nextProcessID()
            return processState.lease(processID: pid)
        }
        let transport = ContainerizationHelperClientTransport { frame, _, _, expectedPID in
            guard let expectedPID else {
                throw ContainerizationHelperClientError.socketUnavailable
            }
            return try await helper.exchange(frame: frame, peerProcessID: expectedPID)
        }
        let client = ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: launcher,
            transport: transport
        )

        _ = try await client.negotiate()
        processState.stop(processID: 101)
        _ = try await client.negotiate()

        let operations = await helper.operations()
        XCTAssertEqual(processState.launchedProcessIDs, [101, 102])
        XCTAssertEqual(operations, [.negotiate, .negotiate])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configuration.socketURL.path))
    }

    func testClientRetriesPeerAuthenticationFailureDuringFreshLaunch() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let processState = LockedProcessState()
        let launcher = ContainerizationHelperProcessLauncher { _ in
            processState.recordLaunch(processID: 401)
            return processState.lease(processID: 401)
        }
        let transport = ContainerizationHelperClientTransport { frame, _, _, expectedPID in
            guard expectedPID == 401 else {
                throw ContainerizationHelperClientError.socketUnavailable
            }
            if processState.consumeInitialPeerAuthenticationFailure() {
                throw ContainerizationHelperClientError.peerAuthenticationFailed
            }
            return try await helper.exchange(frame: frame, peerProcessID: 401)
        }
        let client = ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: launcher,
            transport: transport
        )

        let negotiated = try await client.negotiate()
        let operations = await helper.operations()

        XCTAssertEqual(negotiated, snapshot())
        XCTAssertEqual(processState.launchCount, 1)
        XCTAssertEqual(operations, [.negotiate])
    }

    func testProbeLeaseReleasePreservesExistingHelperWithoutShutdown() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let state = LockedProcessState()
        let client = ContainerizationHelperClient(configuration: fixture.configuration,
            launcher: ContainerizationHelperProcessLauncher { _ in state.lease(processID: state.nextProcessID()) },
            transport: ContainerizationHelperClientTransport { frame, _, _, _ in
                try await helper.exchange(frame: frame, peerProcessID: 900)
            })
        _ = try await client.negotiate()
        try await client.releaseProbeOwnedLease()
        XCTAssertEqual(state.launchCount, 0)
        let operations = await helper.operations()
        XCTAssertEqual(operations, [.negotiate])
    }

    func testProbeLeaseReleaseRequiresVerifiedProcessTermination() async throws {
        let fixture = try ClientFixture(); let helper = ScriptedHelper(snapshot: snapshot())
        let client = ContainerizationHelperClient(configuration: fixture.configuration,
            launcher: ContainerizationHelperProcessLauncher { _ in
                ContainerizationHelperProcessLease(processID: 800, isRunning: { true }, terminate: {})
            }, transport: ContainerizationHelperClientTransport { frame, _, _, expectedPID in
                guard let expectedPID else { throw ContainerizationHelperClientError.socketUnavailable }
                return try await helper.exchange(frame: frame, peerProcessID: expectedPID)
            })
        _ = try await client.negotiate()
        do { try await client.releaseProbeOwnedLease(); XCTFail("expected termination refusal") }
        catch { XCTAssertEqual(error as? ContainerizationHelperClientError, .helperExited) }
        let operations = await helper.operations()
        XCTAssertEqual(operations, [.negotiate])
    }

    func testProbeLeaseReleaseRemovesOwnedSocketAndRejectsReplacement() async throws {
        for replaced in [false, true] {
            let fixture = try ClientFixture()
            let runtime = try ContainerizationHelperRuntimeDirectory.prepare(at: fixture.runtimeDirectoryURL)
            let socket = try runtime.makeListeningSocket()
            defer { try? socket.closeAndRemove() }
            var metadata = stat()
            XCTAssertEqual(lstat(runtime.socketURL.path, &metadata), 0)
            let device = UInt64(metadata.st_dev); let inode = UInt64(metadata.st_ino)
            let helper = ScriptedHelper(snapshot: snapshot()); let state = LockedProcessState()
            let client = ContainerizationHelperClient(configuration: fixture.configuration,
                launcher: ContainerizationHelperProcessLauncher { _ in state.lease(processID: state.nextProcessID()) },
                transport: ContainerizationHelperClientTransport { frame, _, _, expectedPID in
                    guard let expectedPID else { throw ContainerizationHelperClientError.socketUnavailable }
                    let response = try await helper.exchange(frame: frame, peerProcessID: expectedPID)
                    return ContainerizationHelperTransportResponse(frame: response.frame, peerProcessID: expectedPID,
                        socketDevice: device, socketInode: inode)
                })
            _ = try await client.negotiate()
            if replaced {
                XCTAssertEqual(unlink(runtime.socketURL.path), 0)
                try Data("replacement".utf8).write(to: runtime.socketURL)
                XCTAssertEqual(chmod(runtime.socketURL.path, 0o600), 0)
                do { try await client.releaseProbeOwnedLease(); XCTFail("expected replacement refusal") }
                catch { XCTAssertEqual(error as? ContainerizationHelperClientError, .socketUnsafe) }
                XCTAssertEqual(try Data(contentsOf: runtime.socketURL), Data("replacement".utf8))
            } else {
                try await client.releaseProbeOwnedLease()
                XCTAssertFalse(FileManager.default.fileExists(atPath: runtime.socketURL.path))
                try await client.releaseProbeOwnedLease()
            }
            let operations = await helper.operations()
            XCTAssertEqual(operations, [.negotiate])
            XCTAssertEqual(state.launchCount, 1)
        }
    }

    func testShutdownRemovesOnlyTheOwnedSocketBeforeRelaunch() async throws {
        let fixture = try ClientFixture()
        let runtimeDirectory = try ContainerizationHelperRuntimeDirectory.prepare(
            at: fixture.runtimeDirectoryURL
        )
        let socketLease = try runtimeDirectory.makeListeningSocket()
        defer { try? socketLease.closeAndRemove() }
        var socketMetadata = stat()
        XCTAssertEqual(lstat(runtimeDirectory.socketURL.path, &socketMetadata), 0)
        let socketDevice = UInt64(socketMetadata.st_dev)
        let socketInode = UInt64(socketMetadata.st_ino)

        let helper = ScriptedHelper(snapshot: snapshot())
        let processState = LockedProcessState()
        let launcher = ContainerizationHelperProcessLauncher { _ in
            processState.lease(processID: processState.nextProcessID())
        }
        let transport = ContainerizationHelperClientTransport { frame, _, _, expectedPID in
            guard let expectedPID else {
                throw ContainerizationHelperClientError.socketUnavailable
            }
            let response = try await helper.exchange(frame: frame, peerProcessID: expectedPID)
            return ContainerizationHelperTransportResponse(
                frame: response.frame,
                peerProcessID: expectedPID,
                socketDevice: socketDevice,
                socketInode: socketInode
            )
        }
        let client = ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: launcher,
            transport: transport
        )

        _ = try await client.negotiate()
        await client.shutdown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtimeDirectory.socketURL.path))
        _ = try await client.negotiate()

        XCTAssertEqual(processState.launchedProcessIDs, [101, 102])
        await client.shutdown()
    }

    func testCancellationSendsTypedCancelAndLeavesNoRunningClientTask() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)
        _ = try await client.negotiate()
        await helper.blockOperation(.observe)

        let task = Task { try await client.observe() }
        let observeArrived = await waitForHelperOperation(
            .observe,
            helper: helper
        )
        XCTAssertTrue(observeArrived)
        let recordedObserveRequestID =
            await helper.requestID(for: .observe)
        let observeRequestID =
            try XCTUnwrap(recordedObserveRequestID)
        task.cancel()
        await XCTAssertThrowsErrorAsync(try await task.value) {
            XCTAssertEqual($0 as? ContainerizationHelperClientError, .cancelled)
        }
        let cancellationArrived = await waitForHelperOperation(
            .cancel,
            helper: helper
        )
        XCTAssertTrue(cancellationArrived)
        let operations = await helper.operations()
        let cancellationTargets =
            await helper.cancellationTargetIDs()
        XCTAssertTrue(operations.contains(.cancel))
        XCTAssertEqual(
            cancellationTargets,
            [observeRequestID]
        )
    }

    func testConfigurationRejectsSymlinkAndBroadPermissions() throws {
        let fixture = try ClientFixture()
        XCTAssertNoThrow(try fixture.configuration.validateForLaunch())

        XCTAssertEqual(chmod(fixture.configurationURL.path, S_IRUSR | S_IWUSR | S_IWGRP), 0)
        XCTAssertThrowsError(try fixture.configuration.validateForLaunch()) {
            XCTAssertEqual($0 as? ContainerizationHelperClientError, .unsafeConfiguration)
        }
        XCTAssertEqual(chmod(fixture.configurationURL.path, S_IRUSR | S_IWUSR), 0)

        let symlinkURL = fixture.rootURL.appendingPathComponent("helper-link")
        XCTAssertEqual(symlink(fixture.executableURL.path, symlinkURL.path), 0)
        let linked = try ContainerizationHelperClientConfiguration(
            executableURL: symlinkURL,
            configurationURL: fixture.configurationURL,
            runtimeDirectoryURL: fixture.runtimeDirectoryURL
        )
        XCTAssertThrowsError(try linked.validateForLaunch()) {
            XCTAssertEqual($0 as? ContainerizationHelperClientError, .unsafeExecutable)
        }
    }

    func testPOSIXLauncherUsesExactArgumentsEnvironmentAndWorkingDirectory() throws {
        let fixture = try POSIXLauncherFixture(configurationContents: "wait")
        setenv("HOSTWRIGHT_HELPER_PARENT_SECRET", "must-not-cross-boundary", 1)
        defer { unsetenv("HOSTWRIGHT_HELPER_PARENT_SECRET") }

        let lease = try ContainerizationHelperPOSIXLauncher.launchPrepared(
            configuration: fixture.configuration
        )
        defer { lease.terminate() }
        let evidence = try fixture.waitForEvidence()

        XCTAssertEqual(evidence.arguments, [
            try SecureExecutableResolver.verify(path: fixture.executableURL.path).path,
            "--configuration",
            fixture.configurationURL.path
        ])
        XCTAssertEqual(evidence.workingDirectory, "/")
        XCTAssertEqual(
            Set(evidence.environment),
            Set([
                "HOME=\(FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path)",
                "TMPDIR=\(ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp")"
            ])
        )
        XCTAssertFalse(evidence.environment.contains {
            $0.contains("HOSTWRIGHT_HELPER_PARENT_SECRET") || $0.contains("must-not-cross-boundary")
        })
        XCTAssertEqual(evidence.parentProcessID, lease.processID)
        XCTAssertTrue(lease.isRunning)
    }

    func testPOSIXLauncherTerminationKillsProcessGroupAndReapsLeader() throws {
        let fixture = try POSIXLauncherFixture(configurationContents: "fork")
        let lease = try ContainerizationHelperPOSIXLauncher.launchPrepared(
            configuration: fixture.configuration
        )
        let evidence = try fixture.waitForEvidence()
        let childProcessID = try XCTUnwrap(evidence.childProcessID)
        XCTAssertEqual(evidence.parentProcessID, lease.processID)
        XCTAssertTrue(processExists(lease.processID))
        XCTAssertTrue(processExists(childProcessID))

        lease.terminate()

        XCTAssertFalse(lease.isRunning)
        try assertProcessDisappears(lease.processID)
        try assertProcessDisappears(childProcessID)
        var status: Int32 = 0
        errno = 0
        XCTAssertEqual(waitpid(lease.processID, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
    }

    func testPOSIXLauncherConcurrentTerminationIsIdempotentAcrossLeaderReap() throws {
        let fixture = try POSIXLauncherFixture(configurationContents: "fork")
        let lease = try ContainerizationHelperPOSIXLauncher.launchPrepared(configuration: fixture.configuration)
        defer { lease.terminate() }
        let evidence = try fixture.waitForEvidence()
        let childProcessID = try XCTUnwrap(evidence.childProcessID)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in lease.terminate() }
        XCTAssertFalse(lease.isRunning)
        try assertProcessDisappears(lease.processID)
        try assertProcessDisappears(childProcessID)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in lease.terminate() }
        XCTAssertFalse(lease.isRunning)
        var status: Int32 = 0
        errno = 0
        XCTAssertEqual(waitpid(lease.processID, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
    }

    func testPOSIXLauncherCleansDescendantBeforeReapingNaturallyExitedLeader() throws {
        let fixture = try POSIXLauncherFixture(configurationContents: "fork-exit")
        let lease = try ContainerizationHelperPOSIXLauncher.launchPrepared(
            configuration: fixture.configuration
        )
        let evidence = try fixture.waitForEvidence()
        let childProcessID = try XCTUnwrap(evidence.childProcessID)

        let deadline = Date(timeIntervalSinceNow: 5)
        while lease.isRunning, Date() < deadline { usleep(10_000) }

        XCTAssertFalse(lease.isRunning)
        try assertProcessDisappears(childProcessID)
        var status: Int32 = 0
        errno = 0
        XCTAssertEqual(waitpid(lease.processID, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
    }

    func testRuntimeAdapterRejectsMissingOrInvalidAllocationBeforeCreateRequest() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let adapter = AppleContainerizationRuntimeAdapter(client: directClient(fixture: fixture, helper: helper))
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
        for (cpus, memory): (Int?, UInt64?) in [(nil, nil), (1, nil), (nil, 1), (0, 1), (1, 0), (1, UInt64.max)] {
            let service = DesiredRuntimeService(identity: identity, image: "example.local/demo:latest", cpuCount: cpus, memoryBytes: memory)
            await XCTAssertThrowsErrorAsync(try await adapter.execute(
                PlannedRuntimeAction(kind: .create, identity: identity, resourceIdentifier: identity.managedResourceIdentifier,
                    isDestructive: false, summary: "create", desiredService: service),
                confirmation: RuntimeMutationConfirmation(confirmed: true, reason: "test", planHash: String(repeating: "a", count: 64),
                    context: mutationContext(digest: negotiated.canonicalSHA256))
            )) { error in
                guard case RuntimeAdapterError.commandRejected(classification: .mutating, message: _) = error else {
                    return XCTFail("Expected allocation rejection, got \(error)")
                }
            }
        }
        let payload = await helper.lastCreatePayload()
        XCTAssertNil(payload)
    }

    func testNamedVolumeCreateRequiresDistinctWireOperation() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)
        let adapter = AppleContainerizationRuntimeAdapter(client: client)
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
        let context = mutationContext(digest: negotiated.canonicalSHA256)
        let network = try RuntimeNetworkIdentity(
            logicalName: "backend",
            projectUUID: projectUUID
        )
        let attachment = try RuntimeDesiredNetworkAttachment(
            network: network,
            aliases: ["api"]
        )
        let service = DesiredRuntimeService(
            identity: identity,
            image: "example.local/demo:latest",
            cpuCount: 2,
            memoryBytes: 805_306_368,
            command: ["/bin/demo"],
            environment: [RuntimeEnvironmentValue(name: "MODE", value: "test")],
            networks: [attachment],
            mounts: [.init(source: "/managed/data", target: "/var/lib/q", kind: .volume, access: .readWrite)]
        )
        let createAction = PlannedRuntimeAction(
            kind: .create,
            identity: identity,
            resourceIdentifier: identity.managedResourceIdentifier,
            isDestructive: false,
            summary: "create",
            desiredService: service
        )
        let confirmation = RuntimeMutationConfirmation(
            confirmed: true,
            reason: "test",
            planHash: String(repeating: "a", count: 64),
            context: context
        )

        _ = try await adapter.execute(createAction, confirmation: confirmation)
        let recordedCreatePayload = await helper.lastCreatePayload()
        let createPayload = try XCTUnwrap(recordedCreatePayload)
        XCTAssertEqual(createPayload.volumeMounts, [.init(source: "/managed/data", target: "/var/lib/q",
                                                         kind: .volume, access: .readWrite)])
        let operations = await helper.operations()
        XCTAssertEqual(operations.last, .createWithVolumes)
        XCTAssertFalse(operations.contains(.create))
        XCTAssertThrowsError(try ContainerizationHelperDispatcher.validateCreate(createPayload, operation: .create))
        try ContainerizationHelperDispatcher.validateCreate(createPayload, operation: .createWithVolumes)
    }

    func testRuntimeAdapterBuildsExactOwnedCreateRequestAndSupportsManagedStop() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)
        let adapter = AppleContainerizationRuntimeAdapter(client: client)
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
        let context = mutationContext(digest: negotiated.canonicalSHA256)
        let network = try RuntimeNetworkIdentity(
            logicalName: "backend",
            projectUUID: projectUUID
        )
        let attachment = try RuntimeDesiredNetworkAttachment(
            network: network,
            aliases: ["api"]
        )
        let service = DesiredRuntimeService(
            identity: identity,
            image: "example.local/demo:latest",
            cpuCount: 2,
            memoryBytes: 805_306_368,
            command: ["/bin/demo"],
            environment: [RuntimeEnvironmentValue(name: "MODE", value: "test")],
            networks: [attachment]
        )
        let createAction = PlannedRuntimeAction(
            kind: .create,
            identity: identity,
            resourceIdentifier: identity.managedResourceIdentifier,
            isDestructive: false,
            summary: "create",
            desiredService: service
        )
        let confirmation = RuntimeMutationConfirmation(
            confirmed: true,
            reason: "test",
            planHash: String(repeating: "a", count: 64),
            context: context
        )

        let createEvent = try await adapter.execute(createAction, confirmation: confirmation)
        let recordedCreatePayload = await helper.lastCreatePayload()
        let createPayload = try XCTUnwrap(recordedCreatePayload)
        XCTAssertEqual(createPayload.cpuCount, 2)
        XCTAssertEqual(createPayload.memoryBytes, 805_306_368)
        XCTAssertEqual(createEvent.resourceIdentifier, identity.managedResourceIdentifier)
        XCTAssertEqual(createPayload.resourceUUID, resourceUUID)
        XCTAssertEqual(createPayload.projectUUID, projectUUID)
        XCTAssertEqual(createPayload.environment, [RuntimeInventoryEnvironmentEntry(name: "MODE", value: "test")])
        XCTAssertEqual(createPayload.networks, [attachment])
        let labels = Dictionary(uniqueKeysWithValues: createPayload.labels.map { ($0.key, $0.value) })
        XCTAssertEqual(labels[RuntimeManagedResourceIdentity.providerIDLabel], RuntimeProviderID.appleContainerization.rawValue)
        XCTAssertEqual(labels[RuntimeManagedResourceIdentity.fencingTokenLabel], fencingToken)

        let priorOwnership = try XCTUnwrap(RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization))
        let actual = RuntimeInventoryContainer(runtimeID: "88888888-8888-4888-8888-888888888888", name: identity.managedResourceIdentifier,
            imageReference: service.image, lifecycle: .running, health: .init(availability: .unsupported),
            labels: createPayload.labels, ownership: priorOwnership,
            initConfiguration: .init(executable: "/bin/demo", arguments: [], environment: []), ports: [], mounts: [], networks: [], services: [])
        let actualInventory = try RuntimeInventoryBuilder.build(machine: inventory().machine, containers: [actual], images: [], networks: [], volumes: [])
        await helper.setObservationInventory(actualInventory)
        let stopAction = PlannedRuntimeAction(
            kind: .stop,
            identity: identity,
            resourceIdentifier: identity.managedResourceIdentifier,
            isDestructive: true,
            summary: "stop"
        )
        let stopEvent = try await adapter.execute(stopAction, confirmation: confirmation)
        XCTAssertEqual(stopEvent.resourceIdentifier, identity.managedResourceIdentifier)
        let operations = await helper.operations()
        XCTAssertEqual(Array(operations.suffix(3)), [.create, .observe, .stop])
        let recordedStop = await helper.lastMutationPayload()
        XCTAssertEqual(recordedStop?.expectedOwnership, priorOwnership)

        let operationsBeforeCompletionStart = await helper.operations()
        await XCTAssertThrowsErrorAsync(
            try await adapter.execute(
                PlannedRuntimeAction(
                    kind: .start,
                    identity: identity,
                    resourceIdentifier: identity.managedResourceIdentifier,
                    isDestructive: false,
                    requiresProcessCompletion: true,
                    summary: "completion-aware start"
                ),
                confirmation: confirmation
            )
        ) { error in
            guard case RuntimeAdapterError.mutationUnavailableByPolicy(let message) = error else {
                return XCTFail("Expected mutationUnavailableByPolicy, got \(error).")
            }
            XCTAssertTrue(message.contains("cannot prove"))
        }
        let operationsAfterCompletionStart = await helper.operations()
        XCTAssertEqual(
            operationsAfterCompletionStart,
            operationsBeforeCompletionStart
        )
    }

    func testRuntimeAdapterBindsHelperCreateToExactDigestLock() async throws {
        try await assertHelperCreateImageLock(lockNode: nil, mutationNode: nil, expectsCreate: true)
    }

    func testRuntimeAdapterRequiresExactNodeForClusterImageLock() async throws {
        let worker = UUID()
        try await assertHelperCreateImageLock(lockNode: worker, mutationNode: worker, expectsCreate: true)
        try await assertHelperCreateImageLock(lockNode: worker, mutationNode: UUID(), expectsCreate: false)
        try await assertHelperCreateImageLock(lockNode: worker, mutationNode: nil, expectsCreate: false)
        try await assertHelperCreateImageLock(lockNode: nil, mutationNode: worker, expectsCreate: false)
        try await assertHelperCreateImageLock(lockNode: nil, mutationNode: worker, expectsCreate: false, includesLock: false)
    }

    func testExactHelperStopUsesItsOwnWireOperationAndRequiresLiveAuthority() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let adapter = AppleContainerizationRuntimeAdapter(client: directClient(fixture: fixture, helper: helper))
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
        let context = mutationContext(digest: negotiated.canonicalSHA256, clusterNodeUUID: UUID())
        let ownership = RuntimeInventoryOwnershipEvidence(resourceUUID: context.resourceUUID, projectUUID: context.projectResourceUUID,
            resourceGeneration: context.resourceGeneration, projectGeneration: context.projectGeneration, providerID: context.providerID,
            providerGeneration: context.providerGeneration, fencingToken: context.fencingToken)
        let proof = ContainerizationHelperInstancePayload(resourceIdentifier: identity.managedResourceIdentifier,
            runtimeInstanceUUID: UUID(), expectedOwnership: ownership)
        let confirmation = RuntimeMutationConfirmation(confirmed: true, reason: "test", planHash: String(repeating: "9", count: 64), context: context)
        enum Revoked: Error { case withdrawn }
        do {
            _ = try await RuntimeActivationAuthority.$validator.withValue({ throw Revoked.withdrawn }) {
                try await adapter.stopExactRunningInstance(proof, identity: identity, confirmation: confirmation)
            }
            XCTFail("The helper dispatch must recheck live authority.")
        } catch {}
        let before = await helper.operations()
        XCTAssertEqual(before, [.negotiate])
        _ = try await adapter.passiveInventory(expectedCapabilitySHA256: negotiated.canonicalSHA256)
        _ = try await adapter.stopExactRunningInstance(proof, identity: identity, confirmation: confirmation)
        let operations = await helper.operations()
        XCTAssertEqual(operations, [.negotiate, .observePassive, .stopExact])
    }

    func testExactHelperRunChecksAuthorityAndRefusesAnUnrelatedExit() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let adapter = AppleContainerizationRuntimeAdapter(client: directClient(fixture: fixture, helper: helper))
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
        let context = mutationContext(digest: negotiated.canonicalSHA256, clusterNodeUUID: UUID())
        let ownership = RuntimeInventoryOwnershipEvidence(resourceUUID: context.resourceUUID, projectUUID: context.projectResourceUUID,
            resourceGeneration: context.resourceGeneration, projectGeneration: context.projectGeneration, providerID: context.providerID,
            providerGeneration: context.providerGeneration, fencingToken: context.fencingToken)
        let instance = ContainerizationHelperInstancePayload(resourceIdentifier: identity.managedResourceIdentifier,
            runtimeInstanceUUID: UUID(), expectedOwnership: ownership)
        let request = ContainerizationHelperRunPayload(instance: instance, timeoutSeconds: 45)
        let confirmation = RuntimeMutationConfirmation(confirmed: true, reason: "test", planHash: String(repeating: "9", count: 64), context: context)
        enum Revoked: Error { case withdrawn }
        do {
            _ = try await RuntimeActivationAuthority.$validator.withValue({ throw Revoked.withdrawn }) {
                try await adapter.startExactInstanceToExit(request, identity: identity, confirmation: confirmation)
            }
            XCTFail("A revoked operation reached the helper.")
        } catch {}
        let before = await helper.operations()
        XCTAssertEqual(before, [.negotiate])
        let result = try await adapter.startExactInstanceToExit(request, identity: identity, confirmation: confirmation)
        XCTAssertEqual(result.runtimeInstanceID, instance.runtimeInstanceUUID.uuidString.lowercased())
        XCTAssertEqual(result.initExit, .init(operationID: context.operationID, exitCode: 0))
        await helper.returnWrongRunExit()
        do {
            _ = try await adapter.startExactInstanceToExit(request, identity: identity, confirmation: confirmation)
            XCTFail("An unrelated exit was accepted.")
        } catch {}
        let operations = await helper.operations()
        XCTAssertEqual(operations, [.negotiate, .startToExit, .startToExit])
    }

    private func assertHelperCreateImageLock(
        lockNode: UUID?,
        mutationNode: UUID?,
        expectsCreate: Bool,
        includesLock: Bool = true
    ) async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)
        let adapter = AppleContainerizationRuntimeAdapter(client: client)
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(
            projectName: "demo",
            serviceName: "api"
        )
        let context = mutationContext(digest: negotiated.canonicalSHA256, clusterNodeUUID: mutationNode)
        let descriptor =
            "sha256:\(String(repeating: "a", count: 64))"
        let resolved = "example.local/demo@\(descriptor)"
        let lock = try RuntimeImageDigestLock(
            requestedReference: "example.local/demo:latest",
            resolvedReference: resolved,
            descriptorDigest: descriptor,
            variantDigest:
                "sha256:\(String(repeating: "b", count: 64))",
            operatingSystem: "linux",
            architecture: "arm64",
            providerID: .appleContainerization,
            capabilitySHA256: negotiated.canonicalSHA256,
            nodeUUID: lockNode
        )
        let service = DesiredRuntimeService(
            identity: identity,
            image: resolved,
            imageLock: includesLock ? lock : nil,
            cpuCount: 1,
            memoryBytes: 536_870_912,
            command: ["/bin/demo"]
        )

        let action = PlannedRuntimeAction(
            kind: .create,
            identity: identity,
            resourceIdentifier: identity.managedResourceIdentifier,
            isDestructive: false,
            summary: "create locked",
            desiredService: service
        )
        let confirmation = RuntimeMutationConfirmation(
            confirmed: true,
            reason: "test",
            planHash: String(repeating: "9", count: 64),
            context: context
        )
        if !expectsCreate {
            await XCTAssertThrowsErrorAsync(try await adapter.execute(action, confirmation: confirmation)) { error in
                guard case RuntimeAdapterError.commandRejected(classification: .mutating, message: let message) = error else {
                    return XCTFail("Expected image-lock rejection, got \(error)")
                }
                XCTAssertTrue(message.contains(includesLock ? "matches the confirmed digest lock" : "requires a confirmed node-bound image lock"))
            }
            let operations = await helper.operations()
            XCTAssertEqual(operations, includesLock ? [.negotiate, .localImageEvidence] : [.negotiate])
            return
        }

        _ = try await adapter.execute(action, confirmation: confirmation)

        let createPayload = await helper.lastCreatePayload()
        let operations = await helper.operations()
        XCTAssertEqual(createPayload?.image.reference, resolved)
        XCTAssertEqual(
            Array(operations.suffix(2)),
            [.localImageEvidence, .create]
        )
    }

    func testRuntimeAdapterRejectsHelperDigestLockDriftBeforeCreate() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)
        let adapter = AppleContainerizationRuntimeAdapter(client: client)
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(
            projectName: "demo",
            serviceName: "api"
        )
        let descriptor =
            "sha256:\(String(repeating: "a", count: 64))"
        let resolved = "example.local/demo@\(descriptor)"
        let lock = try RuntimeImageDigestLock(
            requestedReference: "example.local/demo:latest",
            resolvedReference: resolved,
            descriptorDigest: descriptor,
            variantDigest:
                "sha256:\(String(repeating: "c", count: 64))",
            operatingSystem: "linux",
            architecture: "arm64",
            providerID: .appleContainerization,
            capabilitySHA256: negotiated.canonicalSHA256
        )

        await XCTAssertThrowsErrorAsync(
            try await adapter.execute(
                PlannedRuntimeAction(
                    kind: .create,
                    identity: identity,
                    resourceIdentifier:
                        identity.managedResourceIdentifier,
                    isDestructive: false,
                    summary: "reject drift",
                    desiredService: DesiredRuntimeService(
                        identity: identity,
                        image: resolved,
                        imageLock: lock,
                        cpuCount: 1,
                        memoryBytes: 536_870_912
                    )
                ),
                confirmation: RuntimeMutationConfirmation(
                    confirmed: true,
                    reason: "test",
                    planHash: String(repeating: "9", count: 64),
                    context: mutationContext(
                        digest: negotiated.canonicalSHA256
                    )
                )
            )
        ) { error in
            guard case RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: let message
            ) = error else {
                return XCTFail("Expected mutating rejection, got \(error).")
            }
            XCTAssertTrue(message.contains("no longer matches"))
        }
        let operations = await helper.operations()
        let createPayload = await helper.lastCreatePayload()
        XCTAssertEqual(
            operations,
            [.negotiate, .localImageEvidence]
        )
        XCTAssertNil(createPayload)
    }

    func testRuntimeAdapterRejectsMountsBeforeAnyHelperCreateInvocation() async throws {
        let fixture = try ClientFixture()
        let helper = ScriptedHelper(snapshot: snapshot())
        let client = directClient(fixture: fixture, helper: helper)
        let adapter = AppleContainerizationRuntimeAdapter(client: client)
        let negotiated = try await adapter.capabilitySnapshot()
        let identity = RuntimeServiceIdentity(
            projectName: "demo",
            serviceName: "api"
        )
        let service = DesiredRuntimeService(
            identity: identity,
            image: "example.local/demo:latest",
            mounts: [
                RuntimeMountReference(
                    source: "/tmp/input",
                    target: "/input",
                    access: .readOnly
                )
            ]
        )

        await XCTAssertThrowsErrorAsync(
            try await adapter.execute(
                PlannedRuntimeAction(
                    kind: .create,
                    identity: identity,
                    resourceIdentifier: identity.managedResourceIdentifier,
                    isDestructive: false,
                    summary: "reject mounts",
                    desiredService: service
                ),
                confirmation: RuntimeMutationConfirmation(
                    confirmed: true,
                    reason: "test",
                    planHash: String(repeating: "9", count: 64),
                    context: mutationContext(
                        digest: negotiated.canonicalSHA256
                    )
                )
            )
        ) { error in
            guard case RuntimeAdapterError.mutationUnavailableByPolicy(let message) = error else {
                return XCTFail("Expected mutationUnavailableByPolicy, got \(error).")
            }
            XCTAssertTrue(message.contains("managed named volumes"))
        }

        let operations = await helper.operations()
        let createPayload = await helper.lastCreatePayload()
        XCTAssertEqual(operations, [.negotiate])
        XCTAssertNil(createPayload)
    }

    private var inertLauncher: ContainerizationHelperProcessLauncher {
        ContainerizationHelperProcessLauncher { _ in
            ContainerizationHelperProcessLease(
                processID: 7,
                isRunning: { true },
                terminate: {}
            )
        }
    }

    private func directClient(
        fixture: ClientFixture,
        helper: ScriptedHelper
    ) -> ContainerizationHelperClient {
        ContainerizationHelperClient(
            configuration: fixture.configuration,
            launcher: inertLauncher,
            transport: ContainerizationHelperClientTransport { frame, _, _, _ in
                try await helper.exchange(frame: frame, peerProcessID: 7)
            }
        )
    }

    private func snapshot(supportsNativeProbes: Bool = false) -> RuntimeCapabilitySnapshot {
        let implemented: Set<RuntimeProviderFeature> = [
            .observation, .lifecycle, .processControl, .images, .cancellation,
            .timeouts, .errors, .cleanup
        ]
        return RuntimeCapabilitySnapshot(
            descriptor: RuntimeProviderDescriptor(
                providerID: .appleContainerization,
                components: [
                    RuntimeProviderComponent(
                        identifier: .appleContainerizationHelper,
                        version: "0.0.2",
                        build: "test",
                        fingerprint: String(repeating: "a", count: 64)
                    ),
                    RuntimeProviderComponent(
                        identifier: .containerizationHelperProtocolV1,
                        version: "1",
                        build: supportsNativeProbes ? ContainerizationHelperExecProbeRequest.protocolBuild : "test",
                        fingerprint: String(repeating: "b", count: 64)
                    ),
                    RuntimeProviderComponent(
                        identifier: .appleContainerizationFramework,
                        version: "0.35.0",
                        build: "test",
                        fingerprint: String(repeating: "c", count: 64)
                    )
                ],
                minimumMacOSVersion: .init(major: 26),
                supportedArchitectures: [.arm64]
            ),
            host: RuntimeProviderHostPlatform(
                macOSVersion: .init(major: 26),
                macOSBuild: "test",
                architecture: .arm64
            ),
            features: RuntimeProviderFeature.knownValues.map { feature in
                implemented.contains(feature)
                    ? RuntimeProviderFeatureStatus(
                        feature: feature,
                        state: .experimental,
                        reason: .qualificationIncomplete
                    )
                    : RuntimeProviderFeatureStatus(
                        feature: feature,
                        state: .unavailable,
                        reason: .notImplemented
                    )
            }
        )
    }

    private func inventory() throws -> RuntimeInventory {
        try RuntimeInventoryBuilder.build(
            machine: RuntimeInventoryMachine(
                state: .running,
                operatingSystem: "macOS",
                architecture: "arm64",
                runtimeVersion: "0.35.0",
                services: [
                    RuntimeInventoryService(
                        identifier: "hostwright-containerization-helper",
                        state: .running,
                        required: true
                    )
                ]
            ),
            containers: [],
            images: [],
            networks: [],
            volumes: []
        )
    }

    private func mutationContext(digest: String, clusterNodeUUID: UUID? = nil) -> RuntimeMutationContext {
        RuntimeMutationContext(
            providerID: .appleContainerization,
            capabilitySHA256: digest,
            operationID: "operation-1",
            resourceUUID: resourceUUID,
            resourceGeneration: 1,
            projectResourceUUID: projectUUID,
            projectGeneration: 1,
            providerGeneration: 1,
            fencingToken: fencingToken,
            clusterNodeUUID: clusterNodeUUID
        )
    }
}

private struct ActivationPreparationEnvelope: Decodable {
    let operation: ContainerizationHelperOperation
}

private func waitForHelperOperation(
    _ operation: ContainerizationHelperOperation,
    helper: ScriptedHelper,
    timeout: Duration = .seconds(5)
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await helper.operations().contains(operation) {
            return true
        }
        try? await clock.sleep(for: .milliseconds(1))
    }
    return await helper.operations().contains(operation)
}

private final class ClientFixture: @unchecked Sendable {
    let rootURL: URL
    let executableURL: URL
    let configurationURL: URL
    let runtimeDirectoryURL: URL
    let configuration: ContainerizationHelperClientConfiguration

    init() throws {
        rootURL = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(
            "hwc-\(UUID().uuidString.lowercased().prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        executableURL = rootURL.appendingPathComponent("hostwright-containerization-helper")
        configurationURL = rootURL.appendingPathComponent("containerization-helper.json")
        runtimeDirectoryURL = rootURL.appendingPathComponent("runtime", isDirectory: true)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: executableURL.path,
            contents: Data("helper".utf8),
            attributes: [.posixPermissions: 0o700]
        ))
        XCTAssertTrue(FileManager.default.createFile(
            atPath: configurationURL.path,
            contents: Data("{}".utf8),
            attributes: [.posixPermissions: 0o600]
        ))
        configuration = try ContainerizationHelperClientConfiguration(
            executableURL: executableURL,
            configurationURL: configurationURL,
            runtimeDirectoryURL: runtimeDirectoryURL,
            launchTimeoutMilliseconds: 500,
            requestTimeoutMilliseconds: 2_000
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class LockedProcessState: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [pid_t: Bool] = [:]
    private var launches: [pid_t] = []
    private var initialPeerAuthenticationFailureAvailable = true

    var launchCount: Int { lock.withLock { launches.count } }
    var launchedProcessIDs: [pid_t] { lock.withLock { launches } }

    func recordLaunch(processID: pid_t) {
        lock.withLock {
            launches.append(processID)
            running[processID] = true
        }
    }

    func nextProcessID() -> pid_t {
        lock.withLock {
            let processID = pid_t(101 + launches.count)
            launches.append(processID)
            running[processID] = true
            return processID
        }
    }

    func stop(processID: pid_t) {
        lock.withLock { running[processID] = false }
    }

    func consumeInitialPeerAuthenticationFailure() -> Bool {
        lock.withLock {
            guard initialPeerAuthenticationFailureAvailable else { return false }
            initialPeerAuthenticationFailureAvailable = false
            return true
        }
    }

    func lease(processID: pid_t) -> ContainerizationHelperProcessLease {
        ContainerizationHelperProcessLease(
            processID: processID,
            isRunning: { [weak self] in self?.lock.withLock { self?.running[processID] == true } ?? false },
            terminate: { [weak self] in self?.stop(processID: processID) }
        )
    }
}

private final class POSIXLauncherFixture {
    struct Evidence {
        let arguments: [String]
        let environment: [String]
        let workingDirectory: String
        let parentProcessID: pid_t
        let childProcessID: pid_t?
    }

    let rootURL: URL
    let executableURL: URL
    let configurationURL: URL
    let evidenceURL: URL
    let configuration: ContainerizationHelperClientConfiguration

    init(configurationContents: String) throws {
        rootURL = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(
            "hwc-launch-\(UUID().uuidString.lowercased().prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        executableURL = rootURL.appendingPathComponent("hostwright-containerization-helper")
        configurationURL = rootURL.appendingPathComponent("containerization-helper.json")
        evidenceURL = URL(fileURLWithPath: configurationURL.path + ".launch-evidence")
        let sourceURL = rootURL.appendingPathComponent("helper.c")
        try Self.source.write(to: sourceURL, atomically: true, encoding: .utf8)
        let compilation = try SecureSubprocessRunner().run(
            SecureSubprocessRequest(
                executablePath: "/usr/bin/clang",
                arguments: [sourceURL.path, "-o", executableURL.path],
                timeoutMilliseconds: 30_000
            )
        )
        guard compilation.exitStatus == 0 else {
            throw POSIXError(.ENOEXEC)
        }
        guard FileManager.default.createFile(
            atPath: configurationURL.path,
            contents: Data(configurationContents.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw POSIXError(.EIO)
        }
        configuration = try ContainerizationHelperClientConfiguration(
            executableURL: executableURL,
            configurationURL: configurationURL,
            runtimeDirectoryURL: rootURL.appendingPathComponent("runtime", isDirectory: true)
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func waitForEvidence() throws -> Evidence {
        let deadline = Date(timeIntervalSinceNow: 5)
        while Date() < deadline {
            if let data = FileManager.default.contents(atPath: evidenceURL.path),
               let text = String(data: data, encoding: .utf8),
               text.contains("ready=1\n") {
                return try parse(text)
            }
            usleep(10_000)
        }
        throw POSIXError(.ETIMEDOUT)
    }

    private func parse(_ text: String) throws -> Evidence {
        let lines = text.split(separator: "\n").map(String.init)
        let arguments = lines.compactMap { line in
            line.hasPrefix("argv=") ? String(line.dropFirst("argv=".count)) : nil
        }
        let environment = lines.compactMap { line in
            line.hasPrefix("env=") ? String(line.dropFirst("env=".count)) : nil
        }
        guard let workingDirectory = value("cwd", in: lines),
              let parentText = value("parent", in: lines),
              let parent = pid_t(parentText) else {
            throw POSIXError(.EINVAL)
        }
        let child = value("child", in: lines).flatMap(pid_t.init)
        return Evidence(
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            parentProcessID: parent,
            childProcessID: child
        )
    }

    private func value(_ key: String, in lines: [String]) -> String? {
        let prefix = "\(key)="
        return lines.first(where: { $0.hasPrefix(prefix) }).map {
            String($0.dropFirst(prefix.count))
        }
    }

    private static let source = #"""
    #include <limits.h>
    #include <signal.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <unistd.h>

    int main(int argc, char **argv, char **envp) {
        if (argc != 3 || strcmp(argv[1], "--configuration") != 0) return 64;
        char evidence[PATH_MAX];
        if (snprintf(evidence, sizeof(evidence), "%s.launch-evidence", argv[2]) >= sizeof(evidence)) return 65;
        FILE *configuration = fopen(argv[2], "r");
        if (configuration == NULL) return 66;
        char mode[16] = {0};
        if (fgets(mode, sizeof(mode), configuration) == NULL) return 67;
        fclose(configuration);

        pid_t child = 0;
        if (strncmp(mode, "fork", 4) == 0) {
            child = fork();
            if (child < 0) return 68;
            if (child == 0) {
                signal(SIGTERM, SIG_IGN);
                for (;;) pause();
            }
        }

        FILE *output = fopen(evidence, "w");
        if (output == NULL) return 69;
        for (int index = 0; index < argc; index++) fprintf(output, "argv=%s\n", argv[index]);
        for (char **entry = envp; *entry != NULL; entry++) fprintf(output, "env=%s\n", *entry);
        char cwd[PATH_MAX];
        if (getcwd(cwd, sizeof(cwd)) == NULL) return 70;
        fprintf(output, "cwd=%s\n", cwd);
        fprintf(output, "parent=%d\n", getpid());
        if (child > 0) fprintf(output, "child=%d\n", child);
        fprintf(output, "ready=1\n");
        fflush(output);
        fsync(fileno(output));
        fclose(output);
        if (strncmp(mode, "fork-exit", 9) == 0) return 0;
        for (;;) pause();
    }
    """#
}

private func processExists(_ processID: pid_t) -> Bool {
    if kill(processID, 0) == 0 { return true }
    return errno == EPERM
}

private func assertProcessDisappears(
    _ processID: pid_t,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    let deadline = Date(timeIntervalSinceNow: 5)
    while Date() < deadline {
        if !processExists(processID) { return }
        usleep(10_000)
    }
    XCTFail("Process \(processID) remained after process-group termination.", file: file, line: line)
}

private actor ScriptedHelper {
    private struct RoutingEnvelope: Decodable { let operation: ContainerizationHelperOperation }

    private let snapshot: RuntimeCapabilitySnapshot
    private var observationInventory: RuntimeInventory?
    private var recordedOperations: [ContainerizationHelperOperation] = []
    private var recordedIDs: [UUID] = []
    private var recordedDigests: [String] = []
    private var recordedMutationOperationIDs: [String] = []
    private var createPayloads: [ContainerizationHelperCreatePayload] = []
    private var mutationPayloads: [ContainerizationHelperMutationPayload] = []
    private var failures: [ContainerizationHelperOperation: ContainerizationHelperErrorPayload] = [:]
    private var blocked: Set<ContainerizationHelperOperation> = []
    private var cancellationTargets: [UUID] = []
    private var wrongRunExit = false

    func returnWrongRunExit() { wrongRunExit = true }

    init(snapshot: RuntimeCapabilitySnapshot, observationInventory: RuntimeInventory? = nil) {
        self.snapshot = snapshot
        self.observationInventory = observationInventory
    }

    func setFailure(
        operation: ContainerizationHelperOperation,
        error: ContainerizationHelperErrorPayload?
    ) {
        failures[operation] = error
    }

    func blockOperation(_ operation: ContainerizationHelperOperation) {
        blocked.insert(operation)
    }

    func operations() -> [ContainerizationHelperOperation] { recordedOperations }
    func requestCapabilityDigests() -> [String] { recordedDigests }
    func mutationOperationIDs() -> [String] { recordedMutationOperationIDs }
    func cancelledRequestCount() -> Int { cancellationTargets.count }
    func cancellationTargetIDs() -> [UUID] { cancellationTargets }
    func requestID(
        for operation: ContainerizationHelperOperation
    ) -> UUID? {
        guard let index =
                recordedOperations.firstIndex(of: operation),
              recordedIDs.indices.contains(index) else {
            return nil
        }
        return recordedIDs[index]
    }
    func allRequestIDsWereUnique() -> Bool { Set(recordedIDs).count == recordedIDs.count }
    func lastCreatePayload() -> ContainerizationHelperCreatePayload? { createPayloads.last }
    func setObservationInventory(_ value: RuntimeInventory) { observationInventory = value }
    func lastMutationPayload() -> ContainerizationHelperMutationPayload? { mutationPayloads.last }

    func exchange(
        frame: Data,
        peerProcessID: pid_t,
        responseRequestID: UUID? = nil
    ) async throws -> ContainerizationHelperTransportResponse {
        let payload = try ContainerizationHelperFraming.decodeSingleFrame(frame)
        let operation = try JSONDecoder().decode(RoutingEnvelope.self, from: payload).operation
        switch operation {
        case .negotiate:
            let request = try request(ContainerizationHelperEmptyPayload.self, payload)
            return try await respond(request, result: snapshot, peerPID: peerProcessID, responseID: responseRequestID)
        case .observe:
            let request = try request(ContainerizationHelperObservePayload.self, payload)
            let value = try ContainerizationHelperObservation(inventory: observationInventory ?? emptyInventory())
            return try await respond(request, result: value, peerPID: peerProcessID, responseID: responseRequestID)
        case .probeExec:
            let request = try request(ContainerizationHelperExecProbeRequest.self, payload)
            let id = request.payload.arguments == ["/bin/false"] ? UUID() : request.payload.target.runtimeInstanceUUID
            return try await respond(request, result: ContainerizationHelperExecProbeResult(runtimeInstanceUUID: id, exitCode: 0),
                                     peerPID: peerProcessID, responseID: responseRequestID)
        case .observePassive:
            let request = try request(ContainerizationHelperEmptyPayload.self, payload)
            let value = try ContainerizationHelperObservation(inventory: observationInventory ?? emptyInventory())
            return try await respond(request, result: value, peerPID: peerProcessID, responseID: responseRequestID)
        case .observeAfterRunCreateDeadline:
            let request = try request(ContainerizationHelperRunCreateObservation.self, payload)
            let value = try ContainerizationHelperObservation(inventory: observationInventory ?? emptyInventory())
            return try await respond(request, result: value, peerPID: peerProcessID, responseID: responseRequestID)
        case .localImageEvidence:
            let request = try request(ContainerizationHelperImageRequest.self, payload)
            return try await respond(
                request,
                result: ContainerizationHelperImageEvidence(
                    reference: request.payload.reference,
                    descriptorDigest: "sha256:\(String(repeating: "a", count: 64))",
                    variantDigest: "sha256:\(String(repeating: "b", count: 64))",
                    architecture: "arm64",
                    operatingSystem: "linux"
                ),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .resourceUsage:
            let request = try request(ContainerizationHelperResourceRequest.self, payload)
            return try await respond(
                request,
                result: ContainerizationHelperResourceUsage(
                    resourceIdentifier: request.payload.resourceIdentifier,
                    cpuUsageMicroseconds: 1,
                    memoryUsageBytes: 2,
                    memoryLimitBytes: 3,
                    networkReceiveBytes: 4,
                    networkTransmitBytes: 5,
                    blockReadBytes: 6,
                    blockWriteBytes: 7,
                    processCount: 8
                ),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .logs:
            let request = try request(ContainerizationHelperLogsRequest.self, payload)
            let cursorStart = request.payload.maximumBytes == nil
                ? nil
                : request.payload.cursor ?? 0
            let text = request.payload.startAtEnd ? "" : "bounded output"
            return try await respond(
                request,
                result: ContainerizationHelperLogs(
                    resourceIdentifier: request.payload.resourceIdentifier,
                    text: text,
                    lineLimit: request.payload.lineLimit,
                    cursorStart: cursorStart,
                    cursorEnd: cursorStart.map { $0 + UInt64(text.utf8.count) },
                    atCurrentEnd: cursorStart.map { _ in true }
                ),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .networkCapabilities:
            let request = try request(ContainerizationHelperEmptyPayload.self, payload)
            return try await respond(
                request,
                result: RuntimeNetworkProviderCapabilities.appleContainerizationUnavailable,
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .networkInspect:
            let request = try request(RuntimeNetworkInspectRequest.self, payload)
            return try await respond(
                request,
                result: networkResult(
                    request.payload.identity,
                    operation: .inspect,
                    state: .present
                ),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .networkCreate:
            let request = try request(RuntimeNetworkCreateRequest.self, payload)
            return try await respond(
                request,
                result: networkResult(
                    request.payload.identity,
                    operation: .create,
                    state: .present
                ),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .networkAttach, .networkDetach:
            let request = try request(RuntimeNetworkAttachmentRequest.self, payload)
            return try await respond(
                request,
                result: RuntimeNetworkOperationResult(
                    providerID: .appleContainerization,
                    operation: operation == .networkAttach ? .attach : .detach,
                    networkRuntimeIdentifier: request.payload.networkRuntimeIdentifier,
                    networkResourceUUID: request.payload.networkResourceUUID,
                    attachmentUUID: request.payload.attachmentUUID,
                    state: operation == .networkAttach ? .attached : .detached,
                    verified: true
                ),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .networkDelete:
            let request = try request(RuntimeNetworkDeleteRequest.self, payload)
            return try await respond(
                request,
                result: networkResult(
                    request.payload.identity,
                    operation: .delete,
                    state: .missing
                ),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .create, .createWithVolumes:
            let request = try request(ContainerizationHelperCreatePayload.self, payload)
            createPayloads.append(request.payload)
            return try await respond(
                request,
                result: mutationResult(request.payload.resourceIdentifier, lifecycle: .stopped),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .startToExit:
            let request = try request(ContainerizationHelperRunPayload.self, payload)
            let context = try XCTUnwrap(request.mutationContext)
            try request.payload.requireMatching(context)
            let result = RuntimeExitedInstance(runtimeInstanceID: request.payload.instance.runtimeInstanceUUID.uuidString.lowercased(),
                initExit: .init(operationID: wrongRunExit ? "another-operation" : context.operationID, exitCode: 0))
            return try await respond(request, result: result, peerPID: peerProcessID, responseID: responseRequestID)
        case .stopExact, .startExact, .deleteExact:
            let request = try request(ContainerizationHelperInstancePayload.self, payload)
            let context = try XCTUnwrap(request.mutationContext)
            try request.payload.requireMatching(context)
            let lifecycle: RuntimeInventoryLifecycleState = switch operation {
            case .startExact: .running
            case .deleteExact: .missing
            default: .stopped
            }
            return try await respond(request, result: mutationResult(request.payload.resourceIdentifier, lifecycle: lifecycle),
                peerPID: peerProcessID, responseID: responseRequestID)
        case .start, .stop, .restart, .delete:
            let request = try request(ContainerizationHelperMutationPayload.self, payload)
            mutationPayloads.append(request.payload)
            let lifecycle: RuntimeInventoryLifecycleState
            switch operation {
            case .start, .restart: lifecycle = .running
            case .stop: lifecycle = .stopped
            case .delete: lifecycle = .missing
            default: fatalError()
            }
            return try await respond(
                request,
                result: mutationResult(request.payload.resourceIdentifier, lifecycle: lifecycle),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .cancel:
            let request = try request(ContainerizationHelperCancellationPayload.self, payload)
            cancellationTargets.append(request.payload.targetRequestID)
            return try await respond(
                request,
                result: ContainerizationHelperAcknowledgement(accepted: true),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        case .shutdown:
            let request = try request(ContainerizationHelperEmptyPayload.self, payload)
            return try await respond(
                request,
                result: ContainerizationHelperAcknowledgement(accepted: true),
                peerPID: peerProcessID,
                responseID: responseRequestID
            )
        }
    }

    private func networkResult(
        _ identity: RuntimeNetworkIdentity,
        operation: RuntimeNetworkProviderOperation,
        state: RuntimeNetworkResultState
    ) -> RuntimeNetworkOperationResult {
        RuntimeNetworkOperationResult(
            providerID: .appleContainerization,
            operation: operation,
            networkRuntimeIdentifier: identity.runtimeIdentifier,
            networkResourceUUID: identity.resourceUUID,
            state: state,
            verified: true
        )
    }

    private func request<Payload: Codable & Sendable>(
        _ type: Payload.Type,
        _ data: Data
    ) throws -> ContainerizationHelperRequest<Payload> {
        try ContainerizationHelperCanonicalJSON.decodeRequest(type, from: data)
    }

    private func respond<Payload: Codable & Sendable, Result: Codable & Sendable>(
        _ request: ContainerizationHelperRequest<Payload>,
        result: Result,
        peerPID: pid_t,
        responseID: UUID?
    ) async throws -> ContainerizationHelperTransportResponse {
        recordedOperations.append(request.operation)
        recordedIDs.append(request.requestID)
        recordedDigests.append(request.capabilityDigest)
        if let context = request.mutationContext {
            recordedMutationOperationIDs.append(context.operationID)
        }
        if blocked.contains(request.operation) {
            do {
                while !Task.isCancelled { try await Task.sleep(for: .milliseconds(10)) }
            } catch {
                throw CancellationError()
            }
            throw CancellationError()
        }
        let responsePayload: Data
        if let failure = failures[request.operation] {
            responsePayload = try ContainerizationHelperCanonicalJSON.encode(
                ContainerizationHelperErrorEnvelope(
                    requestID: responseID ?? request.requestID,
                    operation: request.operation,
                    error: failure
                )
            )
        } else {
            responsePayload = try ContainerizationHelperCanonicalJSON.encode(
                ContainerizationHelperResultEnvelope(
                    requestID: responseID ?? request.requestID,
                    operation: request.operation,
                    result: result
                )
            )
        }
        return ContainerizationHelperTransportResponse(
            frame: try ContainerizationHelperFraming.frame(responsePayload),
            peerProcessID: peerPID
        )
    }

    private func mutationResult(
        _ identifier: String,
        lifecycle: RuntimeInventoryLifecycleState
    ) -> ContainerizationHelperMutationResult {
        ContainerizationHelperMutationResult(
            resourceIdentifier: identifier,
            lifecycle: lifecycle,
            verified: true
        )
    }

    private func emptyInventory() throws -> RuntimeInventory {
        try RuntimeInventoryBuilder.build(
            machine: RuntimeInventoryMachine(
                state: .running,
                operatingSystem: "macOS",
                architecture: "arm64",
                runtimeVersion: "0.35.0",
                services: [
                    RuntimeInventoryService(
                        identifier: "hostwright-containerization-helper",
                        state: .running,
                        required: true
                    )
                ]
            ),
            containers: [],
            images: [],
            networks: [],
            volumes: []
        )
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ verify: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw.")
    } catch {
        verify(error)
    }
}
