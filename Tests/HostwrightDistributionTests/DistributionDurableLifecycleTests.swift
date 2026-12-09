import Darwin
import Foundation
import HostwrightCore
import HostwrightControlPlane
import HostwrightStorage
@testable import HostwrightState
@testable import HostwrightDistribution
import XCTest

final class DistributionDurableLifecycleTests: XCTestCase {
    private let baselineCommit = String(repeating: "a", count: 40)
    private let candidateCommit = String(repeating: "b", count: 40)

    func testLegacyRollbackPostRestoreCancellationAndInterruptionRecoverCurrentGeneration() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(root: root, name: "observational-dev11",
                version: "0.0.2-dev.11", commit: "7d97d6c9ff878ec567c88e6993d4543ab8f0ad95",
                observationalDaemon: true)
            let candidate = try makeVerifiedArtifact(root: root, name: "rollback-current",
                version: "0.0.2-rc.12", commit: candidateCommit)
            for checkpoint in [DistributionLifecycleCheckpoint.stateMigrated, .verifying] {
                for interruption in [false, true] {
                    let name = "legacy-\(checkpoint.rawValue)-\(interruption)"
                    let prefix = root.appendingPathComponent(name + "-prefix")
                    let stateDirectory = root.appendingPathComponent(name + "-state")
                    try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
                    try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                    let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
                    try MigrationRunner().apply(to: state, throughVersion: 7)
                    let lifecycle = DistributionInstalledLifecycle()
                    _ = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline,
                        prefix: prefix, stateDatabasePath: state.path)
                    _ = try installWithPreparedState(lifecycle: lifecycle, artifact: candidate,
                        prefix: prefix, stateDatabasePath: state.path)
                    try state.withConnection {
                        try $0.run("INSERT INTO projects (id,name,manifest_hash,created_at,updated_at) VALUES ('candidate-only','current','current','2026-10-15T05:00:00Z','2026-10-15T05:00:00Z')")
                    }
                    _ = try lifecycle.prepareStateBinding(prefix: prefix, configuration: state.configuration)
                    let before = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)
                    let cancellation = SecureSubprocessCancellation()
                    let failing = interruption
                        ? DistributionInstalledLifecycle(interruptAfter: checkpoint)
                        : DistributionInstalledLifecycle(cancelAfter: checkpoint)
                    XCTAssertThrowsError(try failing.rollback(prefix: prefix, cancellation: cancellation)) { error in
                        if interruption {
                            XCTAssertEqual(error as? DistributionLifecycleInterruption, .after(checkpoint))
                        } else {
                            self.assertCommandCancelled(error, checkpoint: checkpoint)
                        }
                    }
                    if interruption {
                        XCTAssertEqual(try state.schemaVersion(), 7)
                        XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)
                        let recovered = try lifecycle.recover(prefix: prefix)
                        XCTAssertEqual(recovered.action, .restoredPriorGeneration)
                    }
                    let inspection = try lifecycle.inspect(prefix: prefix)
                    XCTAssertEqual(inspection.readiness, .ready)
                    XCTAssertEqual(inspection.status, before)
                    XCTAssertEqual(try state.schemaVersion(), MigrationRunner.latestSchemaVersion)
                    XCTAssertEqual(try state.withConnection(readOnly: true) {
                        try $0.query("SELECT id FROM projects WHERE id='candidate-only'")
                    }, [["candidate-only"]])
                    XCTAssertEqual(try runInstalled(prefix.appendingPathComponent("bin/hostwright"),
                        arguments: ["--version"]), "0.0.2-rc.12\n")
                    _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
                }
            }
        }
    }

    func testTerminalCleanupProofBindsCompletedGenerationAndExactDispositions() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(root: root, name: "terminal-cleanup", version: "0.0.1", commit: baselineCommit)
            let manifest = DistributionInstallManifest(artifact: artifact.manifest, createdDirectories: [])
            let prefix = root.appendingPathComponent("terminal-prefix")
            let installationID = UUID().uuidString.lowercased()
            let operationID = UUID().uuidString.lowercased()
            let prior = DistributionInstallationStatus(installationID: installationID, generation: 1,
                prefix: prefix.path, installedManifest: manifest, stateDatabasePath: nil,
                service: .notInstalled, rollbackOperationID: nil, updatedAt: DistributionTimestamp.string(Date()))
            let current = DistributionInstallationStatus(installationID: installationID, generation: 2,
                prefix: prefix.path, installedManifest: manifest, stateDatabasePath: nil,
                service: .notInstalled, rollbackOperationID: nil, updatedAt: DistributionTimestamp.string(Date()))
            let descriptorSHA = String(repeating: "a", count: 64)
            let journal = DistributionLifecycleJournal(operationID: operationID, operation: .repair,
                checkpoint: .statusPublished, prefix: prefix.path,
                transactionRelativePath: "\(DistributionLayout.lifecycleDirectoryName)/\(DistributionLayout.lifecycleTransactionsDirectoryName)/\(operationID)",
                fromManifest: manifest, toManifest: manifest,
                stateSnapshot: nil, serviceBefore: .notInstalled, dataPolicy: .preserve,
                startedAt: DistributionTimestamp.string(Date()), priorStatus: prior,
                ownerStateDescriptorSHA256: descriptorSHA)
            func proof(_ selectedJournal: DistributionLifecycleJournal, _ status: DistributionInstallationStatus,
                       deletes: [String]? = nil, descriptor: String? = nil) -> DistributionTerminalCleanup {
                let dispositions = DistributionTerminalCleanup.dispositions(selectedJournal)
                return DistributionTerminalCleanup(schemaVersion: 1, journal: selectedJournal, completedStatus: status,
                    adoptedOwnerReceiptSHA256: String(repeating: "b", count: 64),
                    originalDescriptorSHA256: descriptor ?? descriptorSHA,
                    deleteTransactionRelativePaths: deletes ?? dispositions.delete,
                    retainTransactionRelativePaths: dispositions.retain)
            }
            let published = proof(journal, current)
            try published.validate()
            XCTAssertEqual(published.deleteTransactionRelativePaths, [journal.transactionRelativePath])
            XCTAssertEqual(try JSONDecoder().decode(DistributionTerminalCleanup.self,
                from: DistributionJSON.encode(published)), published)
            XCTAssertThrowsError(try proof(journal, prior).validate())
            XCTAssertThrowsError(try proof(journal, current, deletes: ["../another-installation"]).validate())
            XCTAssertThrowsError(try proof(journal, current, descriptor: String(repeating: "c", count: 64)).validate())
            let compensated = journal.replacing(checkpoint: .compensationPublished)
            try proof(compensated, prior).validate()
            XCTAssertThrowsError(try proof(compensated, current).validate())
            XCTAssertThrowsError(try proof(journal.replacing(checkpoint: .stateMigrated), current).validate())
        }
    }

    func testTerminalCleanupAcceptsLegacyPriorOwnerStatePathFromPairedAdoption() throws {
        try withTerminalOwnerStateFixture { fixture in
            XCTAssertNil(fixture.prior.stateDatabasePath)
            XCTAssertEqual(fixture.prior.installedManifest.schemaVersion, 2)
            XCTAssertEqual(fixture.prior.installedManifest.files.count, 7)
            XCTAssertFalse(String(decoding: try DistributionJSON.encode(fixture.prior), as: UTF8.self)
                .contains("stateDatabasePath"))
            let proof = try fixture.proof()
            try proof.validate(adoptedOwnerReceipt: fixture.receipt)
            XCTAssertEqual(proof.completedStatus.stateDatabasePath, fixture.journal.stateSnapshot?.databasePath)
            XCTAssertEqual(proof.retainTransactionRelativePaths, [fixture.journal.transactionRelativePath])
            XCTAssertTrue(proof.deleteTransactionRelativePaths.isEmpty)
        }
    }

    func testTerminalCleanupRejectsUnexpectedAndUnpairedOwnerStatePaths() throws {
        try withTerminalOwnerStateFixture { fixture in
            let unexpected = fixture.status(stateDatabasePath: fixture.current.stateDatabasePath! + ".other")
            XCTAssertThrowsError(try fixture.proof(status: unexpected).validate(adoptedOwnerReceipt: fixture.receipt))
            XCTAssertThrowsError(try fixture.proof(journal: fixture.journal(snapshot: nil))
                .validate(adoptedOwnerReceipt: fixture.receipt))
            let original = try XCTUnwrap(fixture.journal.stateSnapshot)
            let unpaired = DistributionStateSnapshotRecord(databasePath: original.databasePath,
                snapshotRelativePath: original.snapshotRelativePath, databaseSHA256: original.databaseSHA256,
                databaseBytes: original.databaseBytes, stateSchemaVersion: original.stateSchemaVersion)
            XCTAssertThrowsError(try fixture.proof(journal: fixture.journal(snapshot: unpaired))
                .validate(adoptedOwnerReceipt: fixture.receipt))
            let forged = DistributionStateSnapshotRecord(databasePath: original.databasePath + ".other",
                snapshotRelativePath: original.snapshotRelativePath, databaseSHA256: original.databaseSHA256,
                databaseBytes: original.databaseBytes, stateSchemaVersion: original.stateSchemaVersion,
                ownerSnapshotPath: original.ownerSnapshotPath, ownerUID: original.ownerUID)
            XCTAssertThrowsError(try fixture.proof(journal: fixture.journal(snapshot: forged), status: unexpected)
                .validate(adoptedOwnerReceipt: fixture.receipt))
        }
    }

    func testTerminalCleanupRejectsMismatchedAdoptedOwnerReceipt() throws {
        try withTerminalOwnerStateFixture { fixture in
            let wrongPath = try terminalOwnerReceipt(status: fixture.current,
                databasePath: fixture.receipt.binding.databasePath + ".other")
            XCTAssertThrowsError(try fixture.proof(receipt: wrongPath).validate(adoptedOwnerReceipt: wrongPath))
            let wrongOwner = try terminalOwnerReceipt(status: fixture.current,
                databasePath: fixture.receipt.binding.databasePath, ownerUID: fixture.receipt.binding.ownerUID + 1)
            XCTAssertThrowsError(try fixture.proof(receipt: wrongOwner).validate(adoptedOwnerReceipt: wrongOwner))
            let priorReceipt = try terminalOwnerReceipt(status: fixture.prior,
                databasePath: fixture.receipt.binding.databasePath)
            XCTAssertThrowsError(try fixture.proof(receipt: priorReceipt).validate(adoptedOwnerReceipt: priorReceipt))
            XCTAssertThrowsError(try fixture.proof().validate(adoptedOwnerReceipt: wrongPath))
        }
    }

    func testTerminalCleanupPreservesExistingOwnerStateAndExactCompensation() throws {
        try withTerminalOwnerStateFixture(priorStateBound: true) { fixture in
            try fixture.proof().validate(adoptedOwnerReceipt: fixture.receipt)
            let unexpected = fixture.status(stateDatabasePath: fixture.current.stateDatabasePath! + ".other")
            XCTAssertThrowsError(try fixture.proof(status: unexpected).validate(adoptedOwnerReceipt: fixture.receipt))
            let compensated = fixture.journal.replacing(checkpoint: .compensationPublished)
            let priorReceipt = try terminalOwnerReceipt(status: fixture.prior,
                databasePath: fixture.receipt.binding.databasePath)
            try fixture.proof(journal: compensated, status: fixture.prior, receipt: priorReceipt)
                .validate(adoptedOwnerReceipt: priorReceipt)
            XCTAssertThrowsError(try fixture.proof(journal: compensated)
                .validate(adoptedOwnerReceipt: fixture.receipt))
        }
        try withTerminalOwnerStateFixture { fixture in
            let compensated = fixture.journal.replacing(checkpoint: .compensationPublished)
            let priorReceipt = try terminalOwnerReceipt(status: fixture.prior,
                databasePath: fixture.receipt.binding.databasePath)
            try fixture.proof(journal: compensated, status: fixture.prior, receipt: priorReceipt)
                .validate(adoptedOwnerReceipt: priorReceipt)
            XCTAssertNil(fixture.prior.stateDatabasePath)
        }
    }

    func testOwnerSessionFramesAreBoundedAndRootChildRejectsUnprivilegedEntry() throws {
        struct Frame: Codable, Equatable { let value: String }
        let value = Frame(value: "bounded")
        var buffered = try JSONEncoder().encode(value) + Data([10]) + Data("next-frame".utf8)
        let decoded = try DistributionOwnerStateSessionClient.readFrame(Frame.self, descriptor: -1,
            buffered: &buffered, cancellation: SecureSubprocessCancellation())
        XCTAssertEqual(decoded, value)
        XCTAssertEqual(buffered, Data("next-frame".utf8))
        var oversized = Data(repeating: 97, count: 1_048_576) + Data([10])
        XCTAssertThrowsError(try DistributionOwnerStateSessionClient.readFrame(Frame.self, descriptor: -1,
            buffered: &oversized, cancellation: SecureSubprocessCancellation()))
        XCTAssertThrowsError(try DistributionOwnerStateSessionClient.writeFrame(Frame(value: String(repeating: "a", count: 1_048_576)),
            descriptor: -1, cancellation: SecureSubprocessCancellation()))
        XCTAssertThrowsError(try DistributionOwnerStateSessionService.runRootChild())
    }

    func testOwnerSessionReadRemainsBoundedAndCancellableDuringKeychainApproval() throws {
        struct Frame: Decodable { let value: String }
        let input = Pipe()
        defer {
            try? input.fileHandleForReading.close()
            try? input.fileHandleForWriting.close()
        }
        let descriptor = input.fileHandleForReading.fileDescriptor
        XCTAssertEqual(fcntl(descriptor, F_SETFL, O_NONBLOCK), 0)
        var buffered = Data()
        XCTAssertThrowsError(try DistributionOwnerStateSessionClient.readFrame(Frame.self,
            descriptor: descriptor, buffered: &buffered,
            cancellation: SecureSubprocessCancellation(), timeoutMilliseconds: 1))
        let cancellation = SecureSubprocessCancellation()
        cancellation.cancel()
        let started = Date()
        XCTAssertThrowsError(try DistributionOwnerStateSessionClient.readFrame(Frame.self,
            descriptor: descriptor, buffered: &buffered, cancellation: cancellation))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testOwnerPreparationChallengeBindsActualConfigurationWithoutPrivateJournalAccess() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(root: root, name: "owner-preparation", version: "0.0.1", commit: baselineCommit)
            let prefix = root.appendingPathComponent("owner-prefix")
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            let initial = try lifecycle.install(artifact: artifact, prefix: prefix)
            let challenge = try lifecycle.exportStatePreparationChallenge(prefix: prefix)
            XCTAssertEqual(challenge.installationID, initial.installationID)
            XCTAssertEqual(challenge.generation, initial.generation)
            let stateRoot = root.appendingPathComponent("owner-state")
            try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let statePath = stateRoot.appendingPathComponent("state.sqlite").path
            let resolution = try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: statePath,
                homeDirectory: root.path, environment: [:])
            let configuration = StateStoreConfiguration(localPathResolution: resolution)
            try SQLiteStateStore(configuration: configuration).migrate()
            let privateRoot = prefix.appendingPathComponent(DistributionLayout.lifecycleDirectoryName)
            // The preparation path only requires the public challenge/payload, never private status or its lock.
            let hiddenRoot = prefix.appendingPathComponent("hidden-private-journal")
            try FileManager.default.moveItem(at: privateRoot, to: hiddenRoot)
            defer { try? FileManager.default.moveItem(at: hiddenRoot, to: privateRoot) }
            let receipt = try lifecycle.prepareOwnerStateReceipt(prefix: prefix, configuration: configuration,
                requireEmptyIdentityAuthority: true)
            XCTAssertEqual(receipt.challenge, challenge)
            XCTAssertEqual(receipt.binding.localPathResolution, resolution)
            XCTAssertEqual(receipt.binding.maintenancePaths, try configuration.maintenancePaths())
            XCTAssertEqual(try DistributionOwnerStateProbe.validatedOwnerConfiguration(receipt.binding,
                homeDirectory: root.path), configuration)
            XCTAssertThrowsError(try DistributionOwnerStateProbe.validatedOwnerConfiguration(receipt.binding,
                homeDirectory: stateRoot.path))
            let probeRequest = DistributionOwnerStateProbeRequest(schemaVersion: 1,
                operationID: "00000000-0000-0000-0000-000000000008", receipt: receipt,
                executablePath: prefix.appendingPathComponent("bin/hostwright-dist").path,
                executableSHA256: String(repeating: "a", count: 64),
                executableCodeIdentity: CodeIdentity(teamIdentifier: "993YC3JY4Q", signingIdentifier: "hostwright-dist",
                    codeDirectoryHash: String(repeating: "a", count: 64), validationMode: .installedRequirement))
            try probeRequest.validate()
            XCTAssertThrowsError(try DistributionOwnerStateProbe.executeRootChild(probeRequest))
            XCTAssertThrowsError(try lifecycle.probeAdoptedOwnerState(prefix: prefix))
            let wrongProbe = DistributionOwnerStateProbeRequest(schemaVersion: 1, operationID: probeRequest.operationID,
                receipt: receipt, executablePath: "/tmp/untrusted-helper", executableSHA256: probeRequest.executableSHA256,
                executableCodeIdentity: probeRequest.executableCodeIdentity)
            XCTAssertThrowsError(try wrongProbe.validate())

            XCTAssertEqual(try lifecycle.preparedOwnerStateReceipt(prefix: prefix, configuration: configuration), receipt)
            XCTAssertThrowsError(try lifecycle.preparedOwnerStateReceipt(prefix: prefix,
                configuration: StateStoreConfiguration(explicitDatabasePath: statePath)))
            XCTAssertThrowsError(try lifecycle.prepareOwnerStateReceipt(prefix: prefix,
                configuration: StateStoreConfiguration(explicitDatabasePath: stateRoot.appendingPathComponent("missing.sqlite").path)))
            try SQLiteStateStore(configuration: configuration).controlIdentities.bootstrap(ControlPeerIdentityRecord(
                subjectID: "native-owner", userID: geteuid(), codeIdentity: probeRequest.executableCodeIdentity,
                declaredBySubjectID: "native-owner", declaredAt: "2026-09-13T20:00:00Z", updatedAt: "2026-09-13T20:00:00Z"))
            XCTAssertThrowsError(try lifecycle.prepareOwnerStateReceipt(prefix: prefix, configuration: configuration,
                requireEmptyIdentityAuthority: true))
            let alternatePath = stateRoot.appendingPathComponent("alternate.sqlite").path
            let alternateConfiguration = StateStoreConfiguration(localPathResolution:
                try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: alternatePath,
                    homeDirectory: root.path, environment: [:]))
            try SQLiteStateStore(configuration: alternateConfiguration).migrate()
            XCTAssertThrowsError(try lifecycle.prepareOwnerStateReceipt(prefix: prefix, configuration: alternateConfiguration))
            XCTAssertThrowsError(try lifecycle.adoptOwnerStateReceipt(prefix: prefix,
                receiptPath: URL(fileURLWithPath: receipt.receiptPath)))
            let manifestURL = prefix.appendingPathComponent(DistributionLayout.installManifestFileName)
            let bytes = try Data(contentsOf: manifestURL)
            try (bytes + Data("\n".utf8)).write(to: manifestURL)
            XCTAssertThrowsError(try lifecycle.preparedOwnerStateReceipt(prefix: prefix, configuration: configuration))
            try bytes.write(to: manifestURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: receipt.receiptPath)
            XCTAssertThrowsError(try lifecycle.preparedOwnerStateReceipt(prefix: prefix, configuration: configuration))
        }
    }

    func testCompensationReceiptRecoveryAfterPriorReceiptPublication() throws {
        try withCompensatedOwnerStateFixture { fixture in
            let recorded = try DistributionJSON.decode(DistributionOwnerStateOperationJournal.self, from: fixture.journalURL)
            XCTAssertNotEqual(fixture.receipt, fixture.descriptor.receipt)
            XCTAssertEqual(fixture.trail.verify().health, .healthy)
            XCTAssertEqual(try DistributionJSON.decode(DistributionOwnerStateReceipt.self,
                from: URL(fileURLWithPath: fixture.receipt.receiptPath)), fixture.receipt)
            XCTAssertTrue(try DistributionOwnerStateSessionService.requiresCompensationValidation(fixture.receipt,
                start: DistributionOwnerStateSessionStart(descriptor: fixture.descriptor, recovering: true), ownerUID: geteuid()))
            XCTAssertThrowsError(try DistributionOwnerStateSessionService.requiresCompensationValidation(fixture.receipt,
                start: DistributionOwnerStateSessionStart(descriptor: fixture.descriptor, recovering: false), ownerUID: geteuid()))
            XCTAssertFalse(try DistributionOwnerStateSessionService.requiresCompensationValidation(fixture.descriptor.receipt,
                start: DistributionOwnerStateSessionStart(descriptor: fixture.descriptor, recovering: false), ownerUID: geteuid()))
            XCTAssertNoThrow(try fixture.validate(journal: recorded))
        }
    }

    func testCompensationReceiptRecoveryRejectsForgedReceiptFields() throws {
        try withCompensatedOwnerStateFixture { fixture in
            let changes: [([String], Any)] = [
                (["schemaVersion"], 2),
                (["receiptPath"], fixture.receipt.receiptPath + ".other"),
                (["challenge", "prefix"], fixture.receipt.challenge.prefix + ".other"),
                (["challenge", "installationID"], UUID().uuidString.lowercased()),
                (["challenge", "generation"], fixture.descriptor.toGeneration),
                (["challenge", "installedManifestSHA256"], String(repeating: "f", count: 64)),
                (["binding", "ownerUID"], fixture.receipt.binding.ownerUID + 1),
                (["binding", "databasePath"], fixture.receipt.binding.databasePath + ".other"),
                (["preparedRevision", "databaseSHA256"], String(repeating: "f", count: 64))
            ]
            for (path, value) in changes {
                var fields = try XCTUnwrap(JSONSerialization.jsonObject(with:
                    DistributionJSON.encode(fixture.receipt)) as? [String: Any])
                if path.count == 1 { fields[path[0]] = value }
                else {
                    var nested = try XCTUnwrap(fields[path[0]] as? [String: Any])
                    nested[path[1]] = value
                    fields[path[0]] = nested
                }
                let receipt = try JSONDecoder().decode(DistributionOwnerStateReceipt.self,
                    from: JSONSerialization.data(withJSONObject: fields))
                XCTAssertThrowsError(try fixture.validate(receipt: receipt), path.joined(separator: "."))
            }
        }
    }

    func testCompensationReceiptRecoveryRequiresExactCommittedOwnerJournal() throws {
        try withCompensatedOwnerStateFixture { fixture in
            let original = fixture.journal
            for checkpoint in ["ready", "snapshotted", "migrated", "restored"] {
                let journal = DistributionOwnerStateOperationJournal(schemaVersion: 1,
                    descriptorSHA256: original.descriptorSHA256, descriptor: original.descriptor,
                    snapshot: original.snapshot, checkpoint: checkpoint)
                XCTAssertThrowsError(try fixture.validate(journal: journal), checkpoint)
            }
            let wrongDigest = DistributionOwnerStateOperationJournal(schemaVersion: 1,
                descriptorSHA256: String(repeating: "f", count: 64), descriptor: original.descriptor,
                snapshot: original.snapshot, checkpoint: "committed")
            XCTAssertThrowsError(try fixture.validate(journal: wrongDigest))
            let wrongSchema = DistributionOwnerStateOperationJournal(schemaVersion: 2,
                descriptorSHA256: original.descriptorSHA256, descriptor: original.descriptor,
                snapshot: original.snapshot, checkpoint: "committed")
            XCTAssertThrowsError(try fixture.validate(journal: wrongSchema))
            let descriptor = original.descriptor
            let other = DistributionOwnerStateSessionDescriptor(schemaVersion: 1,
                operationID: UUID().uuidString.lowercased(), receipt: descriptor.receipt,
                fromGeneration: descriptor.fromGeneration, toGeneration: descriptor.toGeneration,
                fromManifest: descriptor.fromManifest, toManifest: descriptor.toManifest,
                helperPath: descriptor.helperPath, helperSHA256: descriptor.helperSHA256,
                helperIdentity: descriptor.helperIdentity)
            let wrongOperation = DistributionOwnerStateOperationJournal(schemaVersion: 1,
                descriptorSHA256: try other.digest, descriptor: other, snapshot: nil, checkpoint: "committed")
            XCTAssertThrowsError(try fixture.validate(journal: wrongOperation))
        }
    }

    func testCompensationReceiptRecoveryRejectsChangedCurrentState() throws {
        try withCompensatedOwnerStateFixture { fixture in
            _ = try fixture.trail.append(AuditAppendInput(subjectID: "owner", requestID: "after-publication",
                action: .operation, outcome: "accepted", reasonCode: "accepted",
                payloadDigest: "sha256:" + String(repeating: "b", count: 64)))
            XCTAssertEqual(fixture.trail.verify().health, .healthy)
            XCTAssertThrowsError(try fixture.validate())
        }
    }

    func testCompensationReceiptRecoveryRejectsChangedPublicChallenge() throws {
        try withCompensatedOwnerStateFixture { fixture in
            let challenge = fixture.receipt.challenge
            let changed = DistributionStatePreparationChallenge(schemaVersion: 1,
                installationID: challenge.installationID, generation: fixture.descriptor.toGeneration,
                prefix: challenge.prefix, installedManifestSHA256: challenge.installedManifestSHA256)
            try DistributionJSON.encode(changed).write(to:
                URL(fileURLWithPath: challenge.prefix).appendingPathComponent(".hostwright-state-preparation-v1.json"))
            XCTAssertThrowsError(try fixture.validate())
        }
    }

    func testPreparedExactStateBindingRequiredBeforeUpgrade() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(root: root, name: "bound-A", version: "0.0.1", commit: baselineCommit)
            let candidate = try makeVerifiedArtifact(root: root, name: "bound-B", version: "0.0.2-dev", commit: candidateCommit)
            let prefix = root.appendingPathComponent("bound-prefix")
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            let initial = try lifecycle.install(artifact: baseline, prefix: prefix)
            XCTAssertThrowsError(try lifecycle.install(artifact: candidate, prefix: prefix))
            XCTAssertThrowsError(try lifecycle.rollback(prefix: prefix))
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).status, initial)
            XCTAssertEqual(try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]), "0.0.1\n")
            let stateDirectory = root.appendingPathComponent("bound-state")
            try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
            try state.migrate()
            let receipt = try lifecycle.prepareStateBinding(prefix: prefix, configuration: state.configuration)
            XCTAssertEqual(receipt.maintenancePaths, try state.configuration.maintenancePaths())
            XCTAssertThrowsError(try lifecycle.preparedStateBinding(prefix: prefix,
                configuration: StateStoreConfiguration(explicitDatabasePath: stateDirectory.appendingPathComponent("wrong.sqlite").path)))
            let upgraded = try lifecycle.install(artifact: candidate, prefix: prefix)
            XCTAssertEqual(upgraded.stateDatabasePath, state.path)
            let rolledBack = try lifecycle.rollback(prefix: prefix)
            XCTAssertEqual(rolledBack.installedManifest.packageVersion, "0.0.1")
            XCTAssertNil(rolledBack.rollbackOperationID)
            XCTAssertEqual(try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]), "0.0.1\n")
        }
    }

    func testPackageLifecycleUsesExistingRepairUpgradeRollbackAndDowngradeRules() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "package-baseline",
                version: "0.0.2-dev.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "package-candidate",
                version: "0.0.2-dev.2",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("package-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let receiptFixture = try makePackageReceiptFixture(root: root)
            let lifecycle = DistributionInstalledLifecycle(
                packageReceiptController: receiptFixture.controller
            )
            let packageLifecycle = DistributionPackageLifecycle(
                receiptController: receiptFixture.controller,
                lifecycle: lifecycle,
                expectedPrefix: prefix,
                expectedStagingRoot: root.appendingPathComponent("unused-package-staging"),
                expectedOwnerUID: geteuid(),
                effectiveUserID: 0,
                verifyExecutableSignatures: false
            )
            let baselineCandidateManifest = try writePackageCandidateManifest(
                baseline.manifest,
                name: "baseline-candidate",
                root: root
            )
            let candidateManifest = try writePackageCandidateManifest(
                candidate.manifest,
                name: "upgrade-candidate",
                root: root
            )
            let baselineOrigin = DistributionPackageOrigin(
                packageIdentifier: DistributionLayout.packageIdentifier,
                packageVersion: "0.0.2.1",
                mostRecentPackageReceiptVersion: "0.0.2.1"
            )
            let candidateOrigin = DistributionPackageOrigin(
                packageIdentifier: DistributionLayout.packageIdentifier,
                packageVersion: "0.0.2.2",
                mostRecentPackageReceiptVersion: "0.0.2.2"
            )

            XCTAssertEqual(
                try packageLifecycle.preflight(
                    candidateManifest: baselineCandidateManifest,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.1"
                ).operation,
                .install
            )
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: prefix.path).isEmpty)

            let installed = try lifecycle.installPackage(
                manifest: baseline.manifest,
                sourceRoot: baseline.extractedRoot,
                prefix: prefix,
                requiredOperation: .install,
                packageOrigin: baselineOrigin,
                cancellation: SecureSubprocessCancellation()
            )
            XCTAssertEqual(installed.packageOrigin, baselineOrigin)
            try Data("0.0.2.1\n".utf8).write(
                to: receiptFixture.marker,
                options: .withoutOverwriting
            )
            XCTAssertEqual(
                try packageLifecycle.preflight(
                    candidateManifest: baselineCandidateManifest,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.1"
                ).operation,
                .repair
            )
            XCTAssertEqual(
                try packageLifecycle.preflight(
                    candidateManifest: candidateManifest,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.2"
                ).operation,
                .upgrade
            )

            let differentCommitManifest = DistributionArtifactManifest(
                artifactID: "hostwright-0.0.2-dev.1-macos-arm64-\(candidateCommit.prefix(12))",
                packageVersion: "0.0.2-dev.1",
                sourceCommit: candidateCommit,
                sourceDirty: false,
                architecture: "arm64",
                createdAt: baseline.manifest.createdAt,
                files: baseline.manifest.files
            )
            let differentCommitCandidate = try writePackageCandidateManifest(
                differentCommitManifest,
                name: "same-version-different-commit",
                root: root
            )
            XCTAssertThrowsError(
                try packageLifecycle.preflight(
                    candidateManifest: differentCommitCandidate,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.1"
                )
            ) { error in
                guard case DistributionError.versionConflict = error else {
                    return XCTFail("expected same-version source conflict, received \(error)")
                }
            }

            let repaired = try installWithPreparedState(lifecycle: lifecycle,
                artifact: baseline,
                prefix: prefix,
                requiredOperation: .repair,
                cancellation: SecureSubprocessCancellation()
            )
            XCTAssertEqual(repaired.generation, 2)
            XCTAssertEqual(repaired.packageOrigin, baselineOrigin)

            XCTAssertThrowsError(
                try installWithPreparedState(lifecycle: lifecycle,
                    artifact: candidate,
                    prefix: prefix,
                    requiredOperation: .upgrade
                )
            ) { error in
                guard case let DistributionError.versionConflict(message) = error else {
                    return XCTFail("expected package upgrade fence, received \(error)")
                }
                XCTAssertTrue(message.contains("hostwright-dist package-apply"))
            }

            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            let upgraded = try lifecycle.installPackage(
                manifest: candidate.manifest,
                sourceRoot: candidate.extractedRoot,
                prefix: prefix,
                requiredOperation: .upgrade,
                packageOrigin: candidateOrigin,
                cancellation: SecureSubprocessCancellation()
            )
            XCTAssertEqual(upgraded.generation, 3)
            XCTAssertEqual(upgraded.packageOrigin, candidateOrigin)
            try Data("0.0.2.2\n".utf8).write(to: receiptFixture.marker, options: .atomic)

            let beforeDowngradeRefusal = try regularFileTreeContents(in: prefix)
            XCTAssertThrowsError(
                try packageLifecycle.preflight(
                    candidateManifest: baselineCandidateManifest,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.1"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .downgradeRefused(
                        installed: "0.0.2-dev.2",
                        candidate: "0.0.2-dev.1"
                    )
                )
            }
            XCTAssertEqual(try regularFileTreeContents(in: prefix), beforeDowngradeRefusal)
            XCTAssertEqual(
                try String(contentsOf: receiptFixture.marker, encoding: .utf8),
                "0.0.2.2\n"
            )

            let rolledBack = try {
                let previousMask = umask(0o077)
                defer { _ = umask(previousMask) }
                return try lifecycle.rollback(prefix: prefix)
            }()
            XCTAssertEqual(rolledBack.installedManifest.packageVersion, "0.0.2-dev.1")
            XCTAssertEqual(rolledBack.packageVersion, "0.0.2.1")
            XCTAssertEqual(rolledBack.mostRecentPackageReceiptVersion, "0.0.2.2")
            XCTAssertEqual(
                try DistributionFileSystem.mode(
                    of: prefix.appendingPathComponent(DistributionLayout.installManifestFileName)
                ),
                0o644
            )
            XCTAssertEqual(
                try packageLifecycle.preflight(
                    candidateManifest: baselineCandidateManifest,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.1"
                ).operation,
                .repair
            )

            let beforeReceiptRefusal = try regularFileTreeContents(in: prefix)
            try Data("0.0.2.7\n".utf8).write(to: receiptFixture.marker, options: .atomic)
            XCTAssertThrowsError(
                try packageLifecycle.preflight(
                    candidateManifest: baselineCandidateManifest,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.1"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("package receipt")
                )
            }
            XCTAssertEqual(try regularFileTreeContents(in: prefix), beforeReceiptRefusal)
            try Data("0.0.2.2\n".utf8).write(to: receiptFixture.marker, options: .atomic)

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    packageReceiptController: receiptFixture.controller,
                    interruptAfter: .intentRecorded
                ).install(
                    artifact: baseline,
                    prefix: prefix,
                    requiredOperation: .repair
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .after(.intentRecorded)
                )
            }
            let beforeRecoveryRefusal = try regularFileTreeContents(in: prefix)
            XCTAssertThrowsError(
                try packageLifecycle.preflight(
                    candidateManifest: baselineCandidateManifest,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.1"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .lifecycleFailed(
                        "package apply requires hostwright-dist recover before mutation"
                    )
                )
            }
            XCTAssertEqual(try regularFileTreeContents(in: prefix), beforeRecoveryRefusal)

            XCTAssertEqual(
                try lifecycle.recover(prefix: prefix).action,
                .restoredPriorGeneration
            )

            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            let upgradedAgain = try lifecycle.installPackage(
                manifest: candidate.manifest,
                sourceRoot: candidate.extractedRoot,
                prefix: prefix,
                requiredOperation: .upgrade,
                packageOrigin: candidateOrigin,
                cancellation: SecureSubprocessCancellation()
            )
            XCTAssertEqual(upgradedAgain.installedManifest.packageVersion, "0.0.2-dev.2")
            XCTAssertThrowsError(
                try lifecycle.installPackage(
                    manifest: baseline.manifest,
                    sourceRoot: baseline.extractedRoot,
                    prefix: prefix,
                    requiredOperation: .upgrade,
                    packageOrigin: baselineOrigin,
                    cancellation: SecureSubprocessCancellation()
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .downgradeRefused(
                        installed: "0.0.2-dev.2",
                        candidate: "0.0.2-dev.1"
                    )
                )
            }
            XCTAssertThrowsError(
                try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
            ) { error in
                guard case let DistributionError.versionConflict(message) = error else {
                    return XCTFail("expected package uninstall fence, received \(error)")
                }
                XCTAssertTrue(message.contains("hostwright-dist package-uninstall"))
            }
        }
    }

    func testOwnerJournalReplacesAnInterruptedStagingWrite() throws {
        try withTemporaryRoot { root in
            let operation = root.appendingPathComponent("owner-operation")
            try DistributionFileSystem.createExclusiveDirectory(operation)
            let journal = operation.appendingPathComponent("owner-journal-v1.json")
            let staged = operation.appendingPathComponent(".owner-journal-v1.json.next")
            try DistributionFileSystem.writeNewFile(Data("{".utf8), to: staged, mode: 0o600)

            try DistributionOwnerStateSessionService.writePrivateJSON(["checkpoint": "migration-prepared"],
                                                                      to: journal, owner: geteuid())

            XCTAssertEqual(try DistributionJSON.decode([String: String].self, from: journal),
                           ["checkpoint": "migration-prepared"])
            XCTAssertFalse(DistributionFileSystem.entryExists(staged))
        }
    }

    func testAuditedMigrationSavesRecoveryBeforeChangingTheDatabase() throws {
        try withTemporaryRoot { root in
            enum Interrupted: Error { case afterReceipt }
            let databaseDirectory = root.appendingPathComponent("database", isDirectory: true)
            try DistributionFileSystem.createExclusiveDirectory(databaseDirectory)
            let store = SQLiteStateStore(path: databaseDirectory.appendingPathComponent("state.sqlite").path)
            let runner = MigrationRunner()
            try runner.apply(to: store, throughVersion: 24)
            let service = StateUpgradeService(store: store)
            let original = try XCTUnwrap(service.verifiedRevision())
            let snapshot = try service.createVerifiedSnapshot(at: databaseDirectory.appendingPathComponent("prior.sqlite").path)
            let keys = InMemoryAuditSigningKeyStore()
            let operationID = UUID().uuidString.lowercased()
            var receipt: Data?
            XCTAssertThrowsError(try DistributionMigrationRecovery.migrate(service: service, snapshot: snapshot,
                operationID: operationID,
                recordBeforePublish: { recovery in
                    XCTAssertEqual(try service.verifiedRevision(), original)
                    receipt = try JSONEncoder().encode(recovery)
                    throw Interrupted.afterReceipt
                }, keyStore: { keys })) { error in
                    XCTAssertTrue(error is Interrupted, String(describing: error))
                }
            XCTAssertEqual(try service.verifiedRevision(), original)
            let recovery = try JSONDecoder().decode(DistributionMigrationRecovery.self, from: XCTUnwrap(receipt))
            try recovery.restore(service: service, snapshot: snapshot,
                                 operationID: operationID, keys: keys)
            XCTAssertEqual(try service.verifiedRevision(), original)

            let interruptedService = StateUpgradeService(store: store, testInterruption: .afterRestorePublishedAndVerified)
            receipt = nil
            XCTAssertThrowsError(try DistributionMigrationRecovery.migrate(service: interruptedService, snapshot: snapshot,
                operationID: operationID, recordBeforePublish: { recovery in
                    receipt = try JSONEncoder().encode(recovery)
                }, keyStore: { keys })) { error in
                    XCTAssertEqual(error as? StateUpgradeTestInterruption, .afterRestorePublishedAndVerified)
                }
            let published = try JSONDecoder().decode(DistributionMigrationRecovery.self, from: XCTUnwrap(receipt))
            let publicationStage = databaseDirectory.appendingPathComponent(".hostwright-state-upgrade-restore-\(operationID).sqlite")
            XCTAssertTrue(DistributionFileSystem.entryExists(publicationStage))
            XCTAssertEqual(try service.verifiedRevision(), published.migratedRevision)
            try published.restore(service: service, snapshot: snapshot, operationID: operationID, keys: keys)
            XCTAssertFalse(DistributionFileSystem.entryExists(publicationStage))
            XCTAssertEqual(try service.verifiedRevision()?.stateSchemaVersion, original.stateSchemaVersion)
        }
    }

    func testStablePackageUpgradesToExactNextReleaseCandidate() throws {
        try exerciseStablePackageUpgrade(fromLegacySchema: false)
    }

    func testStablePackageUpgradesToExactRehearsalBuildAndAdoptsState() throws {
        try exerciseStablePackageUpgrade(
            fromLegacySchema: true, candidateVersion: "0.0.3-dev.1", targetReceipt: "0.0.3.1"
        )
    }

    func testStablePackageUpgradesAndAdoptsExistingStandaloneProject() throws {
        try exerciseStablePackageUpgrade(fromLegacySchema: true)
    }

    func testInterruptedAuditedSchemaPackageUpgradeBeforeReceiptRecoversOriginalGeneration() throws {
        try exerciseStablePackageUpgrade(fromLegacySchema: true, interruptAt: .stateMigrating)
    }

    func testInterruptedAuditedSchemaPackageUpgradeRecoversOriginalGeneration() throws {
        try exerciseStablePackageUpgrade(fromLegacySchema: true, interruptAt: .stateMigrated)
    }

    func testInterruptedAuditedSchemaPackageUpgradeRefusesToDiscardNewState() throws {
        try exerciseStablePackageUpgrade(fromLegacySchema: true, interruptAt: .stateMigrated, advanceState: true)
    }

    func testPackageReceiptRecoveryRequiresTheExactPriorReceiptAndPreservesRollback() throws {
        try exerciseStablePackageUpgrade(fromLegacySchema: false, retryBeforeReceipt: true)
    }

    private func exerciseStablePackageUpgrade(
        fromLegacySchema: Bool, interruptAt: DistributionLifecycleCheckpoint? = nil, advanceState: Bool = false,
        retryBeforeReceipt: Bool = false, candidateVersion: String = "0.0.3-rc.1",
        targetReceipt: String = "0.0.3.1001"
    ) throws {
        try withTemporaryRoot { root in
            let prefix = root.appendingPathComponent("stable-upgrade-prefix", isDirectory: true)
            let staging = root.appendingPathComponent("InstallerPayload", isDirectory: true)
            let candidateStaging = root.appendingPathComponent("CandidatePayload", isDirectory: true)
            _ = try writeUnsignedPackagePayload(at: staging, version: "0.0.2", commit: baselineCommit)
            let candidate = try writeUnsignedPackagePayload(at: candidateStaging, version: candidateVersion, commit: candidateCommit)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let receipt = try makePackageReceiptFixture(root: root)
            let auditKeys = InMemoryAuditSigningKeyStore()
            let managedService = DistributionManagedLaunchdServiceConfiguration(
                domain: "gui/\(geteuid())", label: "dev.hostwright.tests.\(UUID().uuidString.lowercased())",
                propertyListURL: root.appendingPathComponent("isolated-launch-agent.plist")
            )
            let lifecycle = DistributionInstalledLifecycle(packageReceiptController: receipt.controller,
                managedService: managedService, rollbackAuditKeyStore: { _ in auditKeys },
                rollbackCodeIdentity: { _ in throw DistributionError.lifecycleFailed("unsigned lifecycle fixture") })
            let package = DistributionPackageLifecycle(
                receiptController: receipt.controller, lifecycle: lifecycle,
                expectedPrefix: prefix, expectedStagingRoot: staging,
                expectedOwnerUID: geteuid(), effectiveUserID: 0, verifyExecutableSignatures: false
            )
            let identifier = DistributionLayout.packageIdentifier
            let baselineReceipt = "0.0.2.2000"
            let unequalCandidateReceipt = targetReceipt == "0.0.3.1" ? "0.0.3.1001" : "0.0.3.1"
            let installed = try package.apply(stagedRoot: staging, prefix: prefix,
                packageIdentifier: identifier, packageVersion: baselineReceipt, teamIdentifier: "TESTTEAM01")
            XCTAssertEqual(installed.operation, .install)
            XCTAssertEqual(installed.status.installedManifest.packageVersion, "0.0.2")
            try Data(baselineReceipt.utf8).write(to: receipt.marker, options: .withoutOverwriting)
            let unrelated = prefix.appendingPathComponent("unmanaged.txt")
            let unrelatedBytes = Data("leave this file intact".utf8)
            try unrelatedBytes.write(to: unrelated, options: .withoutOverwriting)

            let exactCandidate = try writePackageCandidateManifest(candidate, name: "next-rc-candidate", root: root)
            let unchanged = try regularFileTreeContents(in: prefix)
            XCTAssertThrowsError(try package.preflight(candidateManifest: exactCandidate, prefix: prefix,
                packageIdentifier: identifier, packageVersion: unequalCandidateReceipt)) { error in
                XCTAssertEqual(error as? DistributionError,
                    .invalidArtifact("candidate manifest version does not match the requested package version"))
            }
            let preview = try package.preflight(candidateManifest: exactCandidate, prefix: prefix,
                packageIdentifier: identifier, packageVersion: targetReceipt)
            XCTAssertEqual(preview.operation, .upgrade)
            XCTAssertEqual(preview.receipt.version, targetReceipt)
            XCTAssertEqual(preview.artifactID, candidate.artifactID)
            XCTAssertEqual(preview.sourceCommit, candidateCommit)
            XCTAssertEqual(try regularFileTreeContents(in: prefix), unchanged)

            try FileManager.default.removeItem(at: staging)
            try FileManager.default.moveItem(at: candidateStaging, to: staging)
            XCTAssertThrowsError(try package.apply(stagedRoot: staging, prefix: prefix,
                packageIdentifier: identifier, packageVersion: unequalCandidateReceipt, teamIdentifier: "TESTTEAM01")) { error in
                XCTAssertEqual(error as? DistributionError,
                    .invalidArtifact("package receipt version does not match the staged manifest"))
            }
            XCTAssertEqual(try regularFileTreeContents(in: prefix), unchanged)
            let directory = root.appendingPathComponent("v002-owner-state")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let database = directory.appendingPathComponent("state.sqlite").path
            let store = SQLiteStateStore(path: database)
            let migrations = MigrationRunner()
            let startingSchema = fromLegacySchema ? 24 : MigrationRunner.latestSchemaVersion
            try migrations.apply(to: store, throughVersion: startingSchema)
            let events = EventLedger(store: store)
            func event(_ id: String) -> EventRecord {
                EventRecord(id: id, timestamp: DistributionTimestamp.string(Date()), severity: .info,
                    type: "distribution.test.event", source: "distribution-tests", projectID: nil,
                    serviceName: nil, runtimeAdapter: nil, message: id, payloadJSONRedacted: "{}")
            }
            let priorEvent = event("before-package-upgrade")
            let owner = OwnershipRecord(id: "v002-standalone-web", resourceIdentifier: "hostwright-demo-web",
                resourceType: "container", projectID: "project-demo", serviceName: "web", runtimeAdapter: "AppleContainerCLIAdapter",
                createdAt: priorEvent.timestamp, observedAt: priorEvent.timestamp, cleanupEligible: true, metadataJSONRedacted: "{}")
            let projectID = try XCTUnwrap(owner.projectResourceUUID)
            let projectUUID = try XCTUnwrap(UUID(uuidString: projectID))
            try store.withConnection { connection in
                try connection.run("""
                    INSERT INTO projects (id, name, manifest_hash, created_at, updated_at, resource_uuid)
                    VALUES ('project-demo', 'demo', ?, ?, ?, ?)
                    """, bindings: [.text(String(repeating: "a", count: 64)), .text(owner.createdAt), .text(owner.createdAt), .text(projectID)])
                try OwnershipRepository.insert(owner, on: connection)
                try EventLedger.insert(priorEvent, on: connection)
            }
            _ = try lifecycle.prepareStateBinding(prefix: prefix, configuration: store.configuration)
            XCTAssertEqual(try migrations.compatibleSchemaVersion(in: store), startingSchema)
            if let interruptAt {
                let originalRevision = try StateUpgradeService(store: store).verifiedRevision()
                let interruptedLifecycle = DistributionInstalledLifecycle(packageReceiptController: receipt.controller,
                    managedService: managedService, rollbackAuditKeyStore: { _ in auditKeys },
                    rollbackCodeIdentity: { _ in throw DistributionError.lifecycleFailed("unsigned lifecycle fixture") },
                    interruptAfter: interruptAt, interruptAfterCompensationRestoreCount: 1)
                let interruptedPackage = DistributionPackageLifecycle(
                    receiptController: receipt.controller, lifecycle: interruptedLifecycle,
                    expectedPrefix: prefix, expectedStagingRoot: staging,
                    expectedOwnerUID: geteuid(), effectiveUserID: 0, verifyExecutableSignatures: false
                )
                XCTAssertThrowsError(try interruptedPackage.apply(stagedRoot: staging, prefix: prefix,
                    packageIdentifier: identifier, packageVersion: targetReceipt, teamIdentifier: "TESTTEAM01"))
                let pending = try XCTUnwrap(lifecycle.inspect(prefix: prefix).pendingOperation)
                XCTAssertEqual(pending.checkpoint, interruptAt)
                if interruptAt == .stateMigrating {
                    let staged = prefix.appendingPathComponent(".hostwright-lifecycle/transactions/\(pending.operationID)/state/migration-stage")
                    try DistributionFileSystem.createExclusiveDirectory(staged)
                    try DistributionFileSystem.writeNewFile(Data(), to: staged.appendingPathComponent("state.sqlite-wal"), mode: 0o600)
                    let result = try lifecycle.recover(prefix: prefix)
                    XCTAssertEqual(result.action, .restoredPriorGeneration)
                    XCTAssertEqual(result.status?.installedManifest.sourceCommit, baselineCommit)
                    XCTAssertEqual(try StateUpgradeService(store: store).verifiedRevision(), originalRevision)
                    XCTAssertFalse(DistributionFileSystem.entryExists(staged))
                    XCTAssertEqual(try Data(contentsOf: unrelated), unrelatedBytes)
                    return
                }
                XCTAssertEqual(try migrations.compatibleSchemaVersion(in: store), MigrationRunner.latestSchemaVersion)
                XCTAssertTrue(try events.loadAll().contains(priorEvent))
                if advanceState {
                    let later = event("after-interrupted-package-upgrade")
                    try events.append([later])
                    XCTAssertThrowsError(try lifecycle.recover(prefix: prefix)) { error in
                        XCTAssertTrue(String(describing: error).contains("migrated state changed after the interrupted upgrade"))
                    }
                    XCTAssertEqual(try migrations.compatibleSchemaVersion(in: store), MigrationRunner.latestSchemaVersion)
                    XCTAssertTrue(try events.loadAll().contains(later))
                    XCTAssertEqual(try lifecycle.inspect(prefix: prefix).pendingOperation?.checkpoint, .stateMigrated)
                    return
                }
                XCTAssertThrowsError(try interruptedLifecycle.recover(prefix: prefix))
                XCTAssertEqual(try migrations.compatibleSchemaVersion(in: store), startingSchema)
                let result = try lifecycle.recover(prefix: prefix)
                XCTAssertEqual(result.action, .restoredPriorGeneration)
                XCTAssertEqual(result.status?.installedManifest.sourceCommit, baselineCommit)
                XCTAssertEqual(try migrations.compatibleSchemaVersion(in: store), startingSchema)
                XCTAssertEqual(try Data(contentsOf: unrelated), unrelatedBytes)
                return
            }
            let upgraded = try package.apply(stagedRoot: staging, prefix: prefix,
                packageIdentifier: identifier, packageVersion: targetReceipt, teamIdentifier: "TESTTEAM01")
            XCTAssertEqual(upgraded.operation, .upgrade)
            XCTAssertEqual(upgraded.status.installationID, installed.status.installationID)
            XCTAssertEqual(upgraded.status.generation, installed.status.generation + 1)
            XCTAssertEqual(upgraded.status.installedManifest.packageVersion, candidateVersion)
            XCTAssertEqual(upgraded.status.installedManifest.sourceCommit, candidateCommit)
            XCTAssertEqual(upgraded.status.packageVersion, targetReceipt)
            XCTAssertNotNil(upgraded.status.rollbackOperationID)
            XCTAssertEqual(upgraded.status.stateDatabasePath, database)
            if retryBeforeReceipt {
                let unchanged = try regularFileTreeContents(in: prefix)
                for unrelatedReceipt in ["0.0.1.1", "0.0.4.2000"] {
                    try Data(unrelatedReceipt.utf8).write(to: receipt.marker, options: .atomic)
                    XCTAssertThrowsError(try package.preflight(candidateManifest: exactCandidate, prefix: prefix,
                        packageIdentifier: identifier, packageVersion: targetReceipt)) { error in
                            XCTAssertEqual(error as? DistributionError, .installOwnershipMismatch("package receipt"))
                        }
                }
                XCTAssertEqual(try regularFileTreeContents(in: prefix), unchanged)
                try Data(baselineReceipt.utf8).write(to: receipt.marker, options: .atomic)
                for _ in 0..<2 {
                    let retry = try package.apply(stagedRoot: staging, prefix: prefix,
                        packageIdentifier: identifier, packageVersion: targetReceipt, teamIdentifier: "TESTTEAM01")
                    XCTAssertEqual(retry.operation, .repair)
                    XCTAssertEqual(retry.status, upgraded.status)
                    XCTAssertEqual(try regularFileTreeContents(in: prefix), unchanged)
                }
                try Data(targetReceipt.utf8).write(to: receipt.marker, options: .atomic)
                XCTAssertEqual(try lifecycle.inspect(prefix: prefix).status, upgraded.status)
                return
            }
            XCTAssertEqual(try migrations.compatibleSchemaVersion(in: store), MigrationRunner.latestSchemaVersion)
            XCTAssertTrue(try events.loadAll().contains(priorEvent))
            let identity = try ClusterControlIdentityRepository(store: store).initialize(
                productVersion: upgraded.status.installedManifest.packageVersion, hasPersistedCredentials: { false },
                recover: { _, _ in nil }, create: { cluster, node in
                    try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: node, generation: 1, authorityDER: Data([1, 2, 3]))
                }
            )
            let reopened = SQLiteStateStore(configuration: store.configuration)
            let adopted = try XCTUnwrap(reopened.ownership.clusterContainers(projectUUID: projectUUID,
                nodeUUID: identity.controlNodeUUID).first)
            XCTAssertTrue(identity.created)
            XCTAssertEqual(adopted.resourceUUID, owner.resourceUUID)
            XCTAssertEqual(adopted.resourceIdentifier, owner.resourceIdentifier)
            XCTAssertEqual(adopted.fencingToken, owner.fencingToken)
            XCTAssertEqual(adopted.clusterPlacement?.epoch, 1)
            XCTAssertEqual(try reopened.desiredStates.loadProject(id: "project-demo").resourceUUID, projectID)
            let candidateEvent = event("after-package-upgrade")
            try events.append([candidateEvent])
            XCTAssertEqual(try Data(contentsOf: unrelated), unrelatedBytes)

            try Data(targetReceipt.utf8).write(to: receipt.marker, options: .atomic)
            let previousMask = umask(0o077)
            defer { _ = umask(previousMask) }
            if fromLegacySchema {
                let refusesBeforeIntent = DistributionInstalledLifecycle(packageReceiptController: receipt.controller,
                    managedService: managedService, rollbackAuditKeyStore: { _ in auditKeys },
                    rollbackCodeIdentity: { _ in throw DistributionError.lifecycleFailed("unsigned lifecycle fixture") },
                    interruptAfter: .intentRecorded)
                let filesBeforeRollback = try regularFileTreeContents(in: prefix)
                XCTAssertThrowsError(try refusesBeforeIntent.rollback(prefix: prefix)) { error in
                    XCTAssertTrue(String(describing: error).contains(
                        "audit-continuous rollback requires compatible current-schema state"), "\(error)")
                }
                XCTAssertEqual(try regularFileTreeContents(in: prefix), filesBeforeRollback)
                let current = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)
                XCTAssertEqual(current, upgraded.status)
                XCTAssertEqual(try migrations.compatibleSchemaVersion(in: reopened), MigrationRunner.latestSchemaVersion)
                XCTAssertEqual(try reopened.ownership.clusterContainers(projectUUID: projectUUID,
                    nodeUUID: identity.controlNodeUUID), [adopted])
                XCTAssertTrue(try events.loadAll().contains(candidateEvent))
                XCTAssertEqual(try Data(contentsOf: unrelated), unrelatedBytes)
                return
            }
            let rolledBack = try lifecycle.rollback(prefix: prefix)
            XCTAssertEqual(rolledBack.installedManifest.packageVersion, "0.0.2")
            XCTAssertEqual(rolledBack.installedManifest.sourceCommit, baselineCommit)
            XCTAssertEqual(rolledBack.packageVersion, baselineReceipt)
            XCTAssertEqual(rolledBack.mostRecentPackageReceiptVersion, targetReceipt)
            XCTAssertEqual(rolledBack.stateDatabasePath, database)
            XCTAssertEqual(try migrations.compatibleSchemaVersion(in: reopened), startingSchema)
            let restoredEvents = try reopened.events.loadAll()
            XCTAssertTrue(restoredEvents.contains(priorEvent))
            XCTAssertFalse(restoredEvents.contains(candidateEvent))
            XCTAssertEqual(try reopened.ownership.loadAll(), [owner])
            XCTAssertNil(try ClusterNodeRepository(store: reopened).localControlIdentity())
            XCTAssertEqual(try Data(contentsOf: unrelated), unrelatedBytes)
        }
    }

    func testPackageUninstallPersistsReceiptCleanupAndRecoverRetriesExactly() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "package-baseline",
                version: "0.0.2-dev.3",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "package-candidate",
                version: "0.0.2-dev.4",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("package-uninstall-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let staging = root.appendingPathComponent("InstallerPayload", isDirectory: true)
            try makePackageStaging(artifact: baseline, at: staging)

            let receiptMarker = root.appendingPathComponent("receipt-present")
            let failForgetMarker = root.appendingPathComponent("fail-forget")
            let blockReceiptMarker = root.appendingPathComponent("block-receipt")
            try Data().write(to: failForgetMarker, options: .withoutOverwriting)
            let pkgutil = root.appendingPathComponent("pkgutil-fixture")
            let pkgutilSource = root.appendingPathComponent("pkgutil-fixture.swift")
            let program = """
            import Foundation
            let arguments = Array(CommandLine.arguments.dropFirst())
            let receipt = "\(receiptMarker.path)"
            let failForget = "\(failForgetMarker.path)"
            let blockReceipt = "\(blockReceiptMarker.path)"
            switch arguments.first {
            case "--pkgs":
                if FileManager.default.fileExists(atPath: blockReceipt) {
                    Thread.sleep(forTimeInterval: 5)
                }
                if FileManager.default.fileExists(atPath: receipt) {
                    print("dev.hostwright.cli")
                }
            case "--pkg-info-plist":
                let version = try String(contentsOfFile: receipt, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                print("<?xml version=\\\"1.0\\\" encoding=\\\"UTF-8\\\"?><plist version=\\\"1.0\\\"><dict><key>pkgid</key><string>dev.hostwright.cli</string><key>pkg-version</key><string>\\(version)</string><key>install-location</key><string></string><key>volume</key><string>/</string></dict></plist>")
            case "--forget":
                if FileManager.default.fileExists(atPath: failForget) {
                    exit(1)
                }
                try FileManager.default.removeItem(atPath: receipt)
            default:
                exit(64)
            }
            """ + "\n"
            try Data(program.utf8).write(to: pkgutilSource, options: .withoutOverwriting)
            let compile = Process()
            compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compile.arguments = ["swiftc", pkgutilSource.path, "-o", pkgutil.path]
            try compile.run()
            compile.waitUntilExit()
            XCTAssertEqual(compile.terminationStatus, 0)

            let owner = geteuid()
            let receipts = DistributionPackageReceiptController(
                executablePath: pkgutil.path,
                stagingRoot: staging,
                stagingOwnerUID: owner
            )
            let lifecycle = DistributionInstalledLifecycle(
                packageReceiptController: receipts
            )
            let packageLifecycle = DistributionPackageLifecycle(
                receiptController: receipts,
                lifecycle: lifecycle,
                expectedPrefix: prefix,
                expectedStagingRoot: staging,
                expectedOwnerUID: owner,
                effectiveUserID: 0,
                verifyExecutableSignatures: false
            )
            XCTAssertThrowsError(
                try packageLifecycle.apply(
                    stagedRoot: staging,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.3",
                    teamIdentifier: "TOO-SHORT"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .invalidArguments(
                        "package-apply requires an exact 10-character Developer Team ID."
                    )
                )
            }
            XCTAssertThrowsError(
                try packageLifecycle.apply(
                    stagedRoot: staging,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.3",
                    teamIdentifier: "OTHERTEAM1"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .invalidArtifact(
                        "staged executable signer team does not match the package trust policy"
                    )
                )
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .notInstalled)
            try Data("0.0.2.3\n".utf8).write(
                to: receiptMarker,
                options: .withoutOverwriting
            )
            XCTAssertThrowsError(
                try packageLifecycle.apply(
                    stagedRoot: staging,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.3",
                    teamIdentifier: "TESTTEAM01"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("package receipt")
                )
            }
            try FileManager.default.removeItem(at: receiptMarker)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .notInstalled)

            let applied = try packageLifecycle.apply(
                stagedRoot: staging,
                prefix: prefix,
                packageIdentifier: DistributionLayout.packageIdentifier,
                packageVersion: "0.0.2.3",
                teamIdentifier: "TESTTEAM01"
            )
            XCTAssertEqual(applied.operation, .install)
            XCTAssertEqual(applied.signerTeamIdentifier, "TESTTEAM01")
            XCTAssertEqual(applied.status.packageVersion, "0.0.2.3")
            XCTAssertNil(applied.status.stateDatabasePath)
            XCTAssertThrowsError(try lifecycle.inspect(prefix: prefix)) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("package receipt")
                )
            }
            let retried = try packageLifecycle.apply(
                stagedRoot: staging,
                prefix: prefix,
                packageIdentifier: DistributionLayout.packageIdentifier,
                packageVersion: "0.0.2.3",
                teamIdentifier: "TESTTEAM01"
            )
            XCTAssertEqual(retried.operation, .repair)
            try Data("0.0.2.1\n".utf8).write(
                to: receiptMarker,
                options: .withoutOverwriting
            )
            XCTAssertThrowsError(try lifecycle.inspect(prefix: prefix)) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("package receipt")
                )
            }
            try Data("0.0.2.3\n".utf8).write(to: receiptMarker, options: .atomic)

            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            let baselineInspection = try lifecycle.inspect(prefix: prefix)
            let baselinePrefix = try regularFileTreeContents(in: prefix)
            try FileManager.default.removeItem(at: staging)
            try makePackageStaging(artifact: candidate, at: staging)

            try FileManager.default.removeItem(at: receiptMarker)
            XCTAssertThrowsError(
                try packageLifecycle.apply(
                    stagedRoot: staging,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.4",
                    teamIdentifier: "TESTTEAM01"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("package receipt")
                )
            }
            try Data("0.0.2.3\n".utf8).write(
                to: receiptMarker,
                options: .withoutOverwriting
            )
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix), baselineInspection)
            XCTAssertEqual(try regularFileTreeContents(in: prefix), baselinePrefix)

            try Data("0.0.2.2\n".utf8).write(to: receiptMarker, options: .atomic)
            XCTAssertThrowsError(
                try packageLifecycle.apply(
                    stagedRoot: staging,
                    prefix: prefix,
                    packageIdentifier: DistributionLayout.packageIdentifier,
                    packageVersion: "0.0.2.4",
                    teamIdentifier: "TESTTEAM01"
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("package receipt")
                )
            }
            try Data("0.0.2.3\n".utf8).write(to: receiptMarker, options: .atomic)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix), baselineInspection)
            XCTAssertEqual(try regularFileTreeContents(in: prefix), baselinePrefix)

            let upgraded = try packageLifecycle.apply(
                stagedRoot: staging,
                prefix: prefix,
                packageIdentifier: DistributionLayout.packageIdentifier,
                packageVersion: "0.0.2.4",
                teamIdentifier: "TESTTEAM01"
            )
            XCTAssertEqual(upgraded.operation, .upgrade)
            XCTAssertEqual(upgraded.status.packageVersion, "0.0.2.4")
            XCTAssertThrowsError(try lifecycle.inspect(prefix: prefix)) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("package receipt")
                )
            }
            try Data("0.0.2.4\n".utf8).write(to: receiptMarker, options: .atomic)

            let inspectionBeforeRemoveRefusal = try lifecycle.inspect(prefix: prefix)
            let prefixBeforeRemoveRefusal = try regularFileTreeContents(in: prefix)
            let stagingBeforeRemoveRefusal = try regularFileTreeContents(in: staging)
            let receiptBeforeRemoveRefusal = try Data(contentsOf: receiptMarker)
            let expectedRemoveRefusal = DistributionError.invalidArguments(
                DistributionPackagePolicy.removeDataUnsupportedMessage
            )

            XCTAssertThrowsError(
                try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
            ) { error in
                XCTAssertEqual(error as? DistributionError, expectedRemoveRefusal)
            }

            let cancelled = SecureSubprocessCancellation()
            cancelled.cancel()
            XCTAssertThrowsError(
                try packageLifecycle.uninstall(
                    prefix: prefix,
                    dataPolicy: .remove,
                    confirmationToken: String(repeating: "a", count: 64),
                    cancellation: cancelled
                )
            ) { error in
                XCTAssertEqual(error as? DistributionError, expectedRemoveRefusal)
            }
            XCTAssertThrowsError(
                try packageLifecycle.uninstall(
                    prefix: prefix,
                    dataPolicy: .preserve,
                    confirmationToken: String(repeating: "a", count: 64)
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .invalidArguments(
                        DistributionPackagePolicy.preserveConfirmationUnsupportedMessage
                    )
                )
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix), inspectionBeforeRemoveRefusal)
            XCTAssertEqual(try regularFileTreeContents(in: prefix), prefixBeforeRemoveRefusal)
            XCTAssertEqual(try regularFileTreeContents(in: staging), stagingBeforeRemoveRefusal)
            XCTAssertEqual(try Data(contentsOf: receiptMarker), receiptBeforeRemoveRefusal)

            XCTAssertThrowsError(
                try packageLifecycle.uninstall(
                    prefix: prefix,
                    dataPolicy: .preserve
                )
            )
            let pending = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(pending.readiness, .recoveryRequired)
            XCTAssertEqual(pending.pendingOperation?.operation, .uninstall)
            XCTAssertEqual(pending.pendingOperation?.dataPolicy, .preserve)
            XCTAssertEqual(pending.status?.pendingReceiptCleanup, true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))

            try FileManager.default.removeItem(at: failForgetMarker)
            try Data().write(to: blockReceiptMarker, options: .withoutOverwriting)
            let cancellation = SecureSubprocessCancellation()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                cancellation.cancel()
            }
            XCTAssertThrowsError(
                try lifecycle.recover(prefix: prefix, cancellation: cancellation)
            ) { error in
                guard case let DistributionError.commandCancelled(command) = error else {
                    return XCTFail("expected receipt cleanup cancellation, received \(error)")
                }
                XCTAssertEqual(command, "list Apple Installer receipts")
            }
            try FileManager.default.removeItem(at: blockReceiptMarker)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)

            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .completedUninstall)
            XCTAssertFalse(FileManager.default.fileExists(atPath: receiptMarker.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: prefix.path).isEmpty)
        }
    }

    func testInterruptedUpgradeRecoversThenUpgradeAndVerifiedRollbackRestoreBinaryAndState() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("hostwright-dist-prefix-durable", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let stateDirectory = root.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
            try MigrationRunner().apply(to: state, throughVersion: 6)
            let seed = try SQLiteConnection(path: state.path, createIfNeeded: false)
            try seed.run(
                """
                INSERT INTO event_ledger (
                    id, timestamp, severity, type, source, project_id, service_name,
                    runtime_adapter, message, payload_json_redacted
                ) VALUES (?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?)
                """,
                bindings: [
                    .text("pre-upgrade-authority"),
                    .text("2026-07-14T16:00:00Z"),
                    .text("info"),
                    .text("distribution.upgrade.test"),
                    .text("distribution-tests"),
                    .text("preserve authoritative state across upgrade rollback"),
                    .text("{}")
                ]
            )
            try seed.close()
            let stateEventsV6 = try eventIDs(state.path)

            let lifecycle = DistributionInstalledLifecycle()
            let installed = try installWithPreparedState(lifecycle: lifecycle,
                artifact: baseline,
                prefix: prefix,
                stateDatabasePath: state.path
            )
            XCTAssertEqual(installed.generation, 1)
            XCTAssertEqual(installed.installedManifest.packageVersion, "0.0.1")
            XCTAssertNil(installed.rollbackOperationID)
            XCTAssertEqual(try state.schemaVersion(), 6)

            let interruptedLifecycle = DistributionInstalledLifecycle(
                interruptAfter: .payloadPublished
            )
            XCTAssertThrowsError(
                try installWithPreparedState(lifecycle: interruptedLifecycle,
                    artifact: candidate,
                    prefix: prefix,
                    stateDatabasePath: state.path
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .after(.payloadPublished)
                )
            }
            let interrupted = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(interrupted.readiness, .recoveryRequired)
            XCTAssertEqual(interrupted.pendingOperation?.operation, .upgrade)

            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .restoredPriorGeneration)
            XCTAssertEqual(recovered.status?.installedManifest.packageVersion, "0.0.1")
            XCTAssertEqual(try state.schemaVersion(), 6)
            XCTAssertEqual(try eventIDs(state.path), stateEventsV6)
            XCTAssertEqual(
                try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]),
                "0.0.1\n"
            )

            let upgraded = try installWithPreparedState(lifecycle: lifecycle,
                artifact: candidate,
                prefix: prefix,
                stateDatabasePath: state.path
            )
            XCTAssertEqual(upgraded.generation, 2)
            XCTAssertEqual(upgraded.installedManifest.packageVersion, "0.0.2-dev")
            XCTAssertNotNil(upgraded.rollbackOperationID)
            XCTAssertEqual(try state.schemaVersion(), MigrationRunner.latestSchemaVersion)

            XCTAssertThrowsError(
                try installWithPreparedState(lifecycle: lifecycle,
                    artifact: baseline,
                    prefix: prefix,
                    stateDatabasePath: state.path
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .downgradeRefused(installed: "0.0.2-dev", candidate: "0.0.1")
                )
            }

            let rolledBack = try lifecycle.rollback(prefix: prefix)
            XCTAssertEqual(rolledBack.generation, 3)
            XCTAssertEqual(rolledBack.installedManifest.packageVersion, "0.0.1")
            XCTAssertNil(rolledBack.rollbackOperationID)
            XCTAssertEqual(try state.schemaVersion(), 6)
            XCTAssertTrue(try eventIDs(state.path).contains("pre-upgrade-authority"))
            XCTAssertEqual(
                try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]),
                "0.0.1\n"
            )

            let removed = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
            XCTAssertTrue(removed.removedPaths.contains("bin/hostwright"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))
            XCTAssertEqual(try state.schemaVersion(), 6)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
        }
    }

    func testRollbackRefusesStatePresenceMismatch() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "rollback-presence-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "rollback-presence-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let lifecycle = DistributionInstalledLifecycle()

            let presentPrefix = root.appendingPathComponent("rollback-present-prefix", isDirectory: true)
            let presentStateDirectory = root.appendingPathComponent("rollback-present-state", isDirectory: true)
            try FileManager.default.createDirectory(at: presentPrefix, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(
                at: presentStateDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let presentState = SQLiteStateStore(
                path: presentStateDirectory.appendingPathComponent("state.sqlite").path
            )
            try MigrationRunner().apply(to: presentState, throughVersion: 6)
            _ = try installWithPreparedState(lifecycle: lifecycle,
                artifact: baseline,
                prefix: presentPrefix,
                stateDatabasePath: presentState.path
            )
            let presentUpgrade = try installWithPreparedState(lifecycle: lifecycle,
                artifact: candidate,
                prefix: presentPrefix,
                stateDatabasePath: presentState.path
            )
            _ = try StateDatabaseRemovalService(store: presentState).removeVerifiedDatabase()

            XCTAssertThrowsError(try lifecycle.rollback(prefix: presentPrefix)) { error in
                guard case let DistributionError.lifecycleFailed(message) = error else {
                    return XCTFail("Expected lifecycle failure, received \(error)")
                }
                XCTAssertTrue(message.contains("state presence no longer matches"))
            }
            let presentInspection = try lifecycle.inspect(prefix: presentPrefix)
            XCTAssertEqual(presentInspection.readiness, .ready)
            XCTAssertEqual(presentInspection.status, presentUpgrade)
            _ = try lifecycle.uninstall(prefix: presentPrefix, dataPolicy: .preserve)

            let absentPrefix = root.appendingPathComponent("rollback-absent-prefix", isDirectory: true)
            let absentStateDirectory = root.appendingPathComponent("rollback-absent-state", isDirectory: true)
            try FileManager.default.createDirectory(at: absentPrefix, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(
                at: absentStateDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let absentState = SQLiteStateStore(
                path: absentStateDirectory.appendingPathComponent("state.sqlite").path
            )
            let absentInitial = try lifecycle.install(artifact: baseline, prefix: absentPrefix,
                stateDatabasePath: absentState.path)
            XCTAssertThrowsError(try lifecycle.prepareStateBinding(prefix: absentPrefix,
                configuration: absentState.configuration))
            XCTAssertThrowsError(try lifecycle.install(artifact: candidate, prefix: absentPrefix,
                stateDatabasePath: absentState.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: absentState.path))
            XCTAssertEqual(try lifecycle.inspect(prefix: absentPrefix).status, absentInitial)
            _ = try lifecycle.uninstall(prefix: absentPrefix, dataPolicy: .preserve)
        }
    }

    func testEveryDurableUpgradeCheckpointRecoversOrFinalizesOneConsistentGeneration() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "checkpoint-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "checkpoint-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let checkpoints: [DistributionLifecycleCheckpoint] = [
                .intentRecorded,
                .payloadStaged,
                .priorPayloadBackedUp,
                .stateBackedUp,
                .payloadPublishing,
                .payloadPublished,
                .stateMigrating,
                .stateMigrated,
                .verifying,
                .statusPublished
            ]

            for (index, checkpoint) in checkpoints.enumerated() {
                let prefix = root.appendingPathComponent(
                    "hostwright-dist-prefix-checkpoint-\(index)",
                    isDirectory: true
                )
                let stateDirectory = root.appendingPathComponent("state-checkpoint-\(index)", isDirectory: true)
                try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(
                    at: stateDirectory,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
                let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
                try MigrationRunner().apply(to: state, throughVersion: 6)
                let lifecycle = DistributionInstalledLifecycle()
                _ = try installWithPreparedState(lifecycle: lifecycle,
                    artifact: baseline,
                    prefix: prefix,
                    stateDatabasePath: state.path
                )

                XCTAssertThrowsError(
                    try DistributionInstalledLifecycle(interruptAfter: checkpoint).install(
                        artifact: candidate,
                        prefix: prefix,
                        stateDatabasePath: state.path
                    ),
                    "checkpoint \(checkpoint.rawValue)"
                ) { error in
                    XCTAssertEqual(
                        error as? DistributionLifecycleInterruption,
                        .after(checkpoint),
                        "checkpoint \(checkpoint.rawValue)"
                    )
                }
                let recovery = try lifecycle.recover(prefix: prefix)
                if checkpoint == .statusPublished {
                    XCTAssertEqual(recovery.action, .completedPublishedGeneration)
                    XCTAssertEqual(recovery.status?.installedManifest.packageVersion, "0.0.2-dev")
                    XCTAssertEqual(try state.schemaVersion(), MigrationRunner.latestSchemaVersion)
                } else {
                    XCTAssertEqual(recovery.action, .restoredPriorGeneration, checkpoint.rawValue)
                    XCTAssertEqual(recovery.status?.installedManifest.packageVersion, "0.0.1")
                    XCTAssertEqual(try state.schemaVersion(), 6)
                }
                XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)
                _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
            }
        }
    }

    func testStatusCanVerifyInstalledPayloadAndRejectChangedDaemon() throws {
        try withTemporaryRoot { root in
            let prefix = root.appendingPathComponent("verified-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            XCTAssertNil(try lifecycle.inspect(prefix: prefix, verifyPayload: true).payloadVerified)

            // Seed the exact on-disk inspection inputs without assembling or signing a distribution.
            let files = try DistributionLayout.payloadModes.keys.sorted().map { path in
                let url = prefix.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let bytes = Data("hostwright test payload: \(path)".utf8)
                let mode = try XCTUnwrap(DistributionLayout.payloadModes[path])
                try DistributionFileSystem.writeNewFile(bytes, to: url, mode: mode)
                return DistributionFileRecord(path: path, sha256: DistributionHash.sha256(data: bytes),
                                              sizeBytes: bytes.count, mode: mode)
            }
            let version = "0.0.1"
            let manifest = DistributionInstallManifest(schemaVersion: 4,
                artifactID: "hostwright-\(version)-macos-arm64-\(baselineCommit.prefix(12))",
                sourceCommit: baselineCommit, packageVersion: version, files: files, createdDirectories: [])
            let metadata = prefix.appendingPathComponent(DistributionLayout.lifecycleDirectoryName, isDirectory: true)
            try DistributionFileSystem.createExclusiveDirectory(metadata)
            try DistributionFileSystem.createExclusiveDirectory(
                metadata.appendingPathComponent(DistributionLayout.lifecycleTransactionsDirectoryName, isDirectory: true)
            )
            let status = DistributionInstallationStatus(installationID: UUID().uuidString.lowercased(), generation: 1,
                prefix: prefix.path, installedManifest: manifest, stateDatabasePath: nil, service: .notInstalled,
                rollbackOperationID: nil, updatedAt: DistributionTimestamp.string(Date()))
            try DistributionFileSystem.writeNewFile(try DistributionJSON.encode(manifest),
                to: prefix.appendingPathComponent(DistributionLayout.installManifestFileName), mode: 0o644)
            try DistributionFileSystem.writeNewFile(try DistributionJSON.encode(status),
                to: metadata.appendingPathComponent(DistributionLayout.lifecycleStatusFileName), mode: 0o600)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix, verifyPayload: true).payloadVerified, true)

            let daemon = prefix.appendingPathComponent("bin/hostwrightd")
            let writer = try FileHandle(forWritingTo: daemon)
            try writer.seekToEnd()
            try writer.write(contentsOf: Data("# a different daemon build".utf8))
            try writer.close()
            XCTAssertNil(try lifecycle.inspect(prefix: prefix).payloadVerified)
            XCTAssertThrowsError(try lifecycle.inspect(prefix: prefix, verifyPayload: true)) {
                XCTAssertEqual($0 as? DistributionError, .installOwnershipMismatch("bin/hostwrightd"))
            }
        }
    }

    func testLegacyManifestAdoptionIsExplicitVerifiedAndRepairMigratesOwnershipSchema() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "legacy-candidate",
                version: "0.0.1",
                commit: String(repeating: "c", count: 40)
            )
            let lifecycle = DistributionInstalledLifecycle()
            let prefix = root.appendingPathComponent("legacy-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            try installLegacyPayload(artifact: artifact, prefix: prefix)

            XCTAssertThrowsError(try lifecycle.inspect(prefix: prefix)) { error in
                guard case let DistributionError.lifecycleFailed(message) = error else {
                    return XCTFail("Expected lifecycle failure, received \(error)")
                }
                XCTAssertTrue(message.contains("adopt-legacy"))
            }
            let adopted = try lifecycle.adoptLegacyInstallation(prefix: prefix)
            XCTAssertEqual(adopted.generation, 1)
            XCTAssertEqual(adopted.installedManifest.schemaVersion, 1)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)
            XCTAssertFalse(DistributionFileSystem.entryExists(
                prefix.appendingPathComponent("bin/hostwright-dist")
            ))

            let repaired = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)
            XCTAssertEqual(repaired.generation, 2)
            XCTAssertEqual(repaired.installedManifest.schemaVersion, 4)
            XCTAssertTrue(try DistributionFileSystem.isRegularNonSymlink(
                prefix.appendingPathComponent("bin/hostwright-dist")
            ))
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
            for path in DistributionLayout.payloadModes.keys {
                XCTAssertFalse(DistributionFileSystem.entryExists(prefix.appendingPathComponent(path)))
            }

            let tamperedPrefix = root.appendingPathComponent("tampered-legacy-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: tamperedPrefix, withIntermediateDirectories: false)
            try installLegacyPayload(artifact: artifact, prefix: tamperedPrefix)
            let binary = tamperedPrefix.appendingPathComponent("bin/hostwright")
            let writer = try FileHandle(forWritingTo: binary)
            try writer.seekToEnd()
            try writer.write(contentsOf: Data("tampered".utf8))
            try writer.close()
            XCTAssertThrowsError(try lifecycle.adoptLegacyInstallation(prefix: tamperedPrefix)) {
                XCTAssertEqual($0 as? DistributionError, .installOwnershipMismatch("bin/hostwright"))
            }
            XCTAssertFalse(DistributionFileSystem.entryExists(
                tamperedPrefix.appendingPathComponent(DistributionLayout.lifecycleDirectoryName)
            ))
        }
    }

    func testSchemaTwoInstallationUpgradesRollsBackAndUninstallsExactly() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "schema-two-baseline",
                version: "0.0.1",
                commit: String(repeating: "1", count: 40)
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "schema-three-candidate",
                version: "0.0.2",
                commit: String(repeating: "2", count: 40)
            )
            let lifecycle = DistributionInstalledLifecycle()
            func makeSchemaTwoPrefix(_ name: String) throws -> URL {
                let prefix = root.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(
                    at: prefix,
                    withIntermediateDirectories: false
                )
                let initial = try installWithPreparedState(lifecycle: lifecycle,
                    artifact: baseline,
                    prefix: prefix
                )
                let priorFiles = baseline.manifest.files.filter {
                    DistributionLayout.legacyPayloadModesV2[$0.path] != nil
                }
                let priorPaths = Set(priorFiles.map(\.path))
                let priorCreatedDirectories = initial.installedManifest.createdDirectories.filter {
                    directory in
                    priorPaths.contains { path in
                        path.hasPrefix("\(directory)/")
                    }
                }
                let priorManifest = DistributionInstallManifest(
                    schemaVersion: 2,
                    artifactID: baseline.manifest.artifactID,
                    sourceCommit: baseline.manifest.sourceCommit,
                    packageVersion: baseline.manifest.packageVersion,
                    files: priorFiles,
                    createdDirectories: priorCreatedDirectories
                )
                try priorManifest.validate()
                for file in baseline.manifest.files where !priorPaths.contains(file.path) {
                    try FileManager.default.removeItem(
                        at: prefix.appendingPathComponent(file.path)
                    )
                }
                for directory in initial.installedManifest.createdDirectories
                    .filter({ !priorCreatedDirectories.contains($0) })
                    .sorted(by: { $0.split(separator: "/").count > $1.split(separator: "/").count }) {
                    try FileManager.default.removeItem(
                        at: prefix.appendingPathComponent(directory, isDirectory: true)
                    )
                }
                let installManifestURL = prefix.appendingPathComponent(
                    DistributionLayout.installManifestFileName
                )
                try FileManager.default.removeItem(at: installManifestURL)
                try DistributionFileSystem.writeNewFile(
                    try DistributionJSON.encode(priorManifest),
                    to: installManifestURL,
                    mode: 0o644
                )
                let priorStatus = DistributionInstallationStatus(
                    installationID: initial.installationID,
                    generation: initial.generation,
                    prefix: initial.prefix,
                    installedManifest: priorManifest,
                    stateDatabasePath: initial.stateDatabasePath,
                    service: initial.service,
                    rollbackOperationID: nil,
                    updatedAt: initial.updatedAt
                )
                let statusURL = prefix
                    .appendingPathComponent(
                        DistributionLayout.lifecycleDirectoryName,
                        isDirectory: true
                    )
                    .appendingPathComponent(
                        DistributionLayout.lifecycleStatusFileName
                    )
                try FileManager.default.removeItem(at: statusURL)
                try DistributionFileSystem.writeNewFile(
                    try DistributionJSON.encode(priorStatus),
                    to: statusURL,
                    mode: 0o600
                )
                XCTAssertEqual(
                    try lifecycle.inspect(prefix: prefix).status?.installedManifest
                        .schemaVersion,
                    2
                )
                return prefix
            }

            let prefix = try makeSchemaTwoPrefix("schema-two-prefix")

            let upgraded = try installWithPreparedState(lifecycle: lifecycle,
                artifact: candidate,
                prefix: prefix
            )
            XCTAssertEqual(upgraded.installedManifest.schemaVersion, 4)
            XCTAssertTrue(try DistributionFileSystem.isRegularNonSymlink(
                prefix.appendingPathComponent(
                    "bin/hostwright-storage-helper"
                )
            ))

            let rolledBack = try lifecycle.rollback(prefix: prefix)
            XCTAssertEqual(rolledBack.installedManifest.schemaVersion, 2)
            XCTAssertFalse(DistributionFileSystem.entryExists(
                prefix.appendingPathComponent(
                    "bin/hostwright-storage-helper"
                )
            ))

            let removed = try lifecycle.uninstall(
                prefix: prefix,
                dataPolicy: .preserve
            )
            XCTAssertFalse(
                removed.removedPaths.contains(
                    "bin/hostwright-storage-helper"
                )
            )
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(
                    atPath: prefix.path
                ),
                []
            )

            let interruptedPrefix = try makeSchemaTwoPrefix(
                "schema-two-interrupted-prefix"
            )
            try prepareFixtureState(lifecycle: lifecycle, prefix: interruptedPrefix)
            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    interruptAfter: .payloadPublished
                ).install(
                    artifact: candidate,
                    prefix: interruptedPrefix
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .after(.payloadPublished)
                )
            }
            XCTAssertEqual(
                try lifecycle.inspect(prefix: interruptedPrefix).readiness,
                .recoveryRequired
            )
            let recovered = try lifecycle.recover(prefix: interruptedPrefix)
            XCTAssertEqual(recovered.action, .restoredPriorGeneration)
            XCTAssertEqual(recovered.status?.installedManifest.schemaVersion, 2)
            _ = try lifecycle.uninstall(
                prefix: interruptedPrefix,
                dataPolicy: .preserve
            )
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(
                    atPath: interruptedPrefix.path
                ),
                []
            )
        }
    }

    func testRepairRestoresMissingOwnedFileAndInterruptedRepairRestoresExactMissingState() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "repair-artifact",
                version: "0.0.1",
                commit: String(repeating: "d", count: 40)
            )
            let prefix = root.appendingPathComponent("repair-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            let baseline = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)
            let missing = prefix.appendingPathComponent("share/doc/hostwright/README.md")
            try FileManager.default.removeItem(at: missing)

            let interrupted = DistributionInstalledLifecycle(interruptAfter: .payloadPublished)
            XCTAssertThrowsError(try installWithPreparedState(lifecycle: interrupted, artifact: artifact, prefix: prefix)) {
                XCTAssertEqual(
                    $0 as? DistributionLifecycleInterruption,
                    .after(.payloadPublished)
                )
            }
            XCTAssertTrue(DistributionFileSystem.entryExists(missing))
            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .restoredPriorGeneration)
            XCTAssertEqual(recovered.status, baseline)
            XCTAssertFalse(DistributionFileSystem.entryExists(missing))
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)

            let repaired = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)
            XCTAssertEqual(repaired.generation, baseline.generation + 1)
            XCTAssertTrue(try DistributionFileSystem.isRegularNonSymlink(missing))
            XCTAssertEqual(
                try DistributionHash.sha256(fileURL: missing),
                try XCTUnwrap(artifact.manifest.files.first { $0.path == "share/doc/hostwright/README.md" }).sha256
            )
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testRequiredOperationRejectsLockedStateMismatchWithoutMutation() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "required-operation-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "required-operation-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("required-operation-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()

            XCTAssertThrowsError(
                try lifecycle.install(
                    artifact: baseline,
                    prefix: prefix,
                    requiredOperation: .upgrade
                )
            ) { error in
                guard case let DistributionError.versionConflict(message) = error else {
                    return XCTFail("Expected version conflict, received \(error)")
                }
                XCTAssertTrue(message.contains("Requested upgrade"))
                XCTAssertTrue(message.contains("requires install"))
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])

            let installed = try installWithPreparedState(lifecycle: lifecycle,
                artifact: baseline,
                prefix: prefix,
                requiredOperation: .install
            )
            XCTAssertThrowsError(
                try lifecycle.install(
                    artifact: baseline,
                    prefix: prefix,
                    requiredOperation: .upgrade
                )
            ) { error in
                guard case let DistributionError.versionConflict(message) = error else {
                    return XCTFail("Expected version conflict, received \(error)")
                }
                XCTAssertTrue(message.contains("Requested upgrade"))
                XCTAssertTrue(message.contains("requires repair"))
            }
            XCTAssertThrowsError(
                try lifecycle.install(
                    artifact: candidate,
                    prefix: prefix,
                    requiredOperation: .repair
                )
            ) { error in
                guard case let DistributionError.versionConflict(message) = error else {
                    return XCTFail("Expected version conflict, received \(error)")
                }
                XCTAssertTrue(message.contains("Requested repair"))
                XCTAssertTrue(message.contains("requires upgrade"))
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).status, installed)

            let upgraded = try installWithPreparedState(lifecycle: lifecycle,
                artifact: candidate,
                prefix: prefix,
                requiredOperation: .upgrade
            )
            XCTAssertEqual(upgraded.generation, 2)
            XCTAssertEqual(upgraded.installedManifest.packageVersion, "0.0.2-dev")
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testRemoveDataRequiresCurrentPlanAndInterruptedRemovalRestoresPayloadAndState() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "remove-data-artifact",
                version: "0.0.1",
                commit: String(repeating: "e", count: 40)
            )
            let prefix = root.appendingPathComponent("remove-data-prefix", isDirectory: true)
            let stateDirectory = root.appendingPathComponent("remove-data-state", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
            try MigrationRunner().apply(to: state)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle,
                artifact: artifact,
                prefix: prefix,
                stateDatabasePath: state.path
            )

            XCTAssertThrowsError(
                try lifecycle.uninstall(prefix: prefix, dataPolicy: .remove)
            ) { error in
                guard case let DistributionError.lifecycleFailed(message) = error else {
                    return XCTFail("Expected lifecycle failure, received \(error)")
                }
                XCTAssertTrue(message.contains("confirmation token"))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)

            let stalePlan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)
            XCTAssertThrowsError(
                try lifecycle.uninstall(
                    prefix: prefix,
                    dataPolicy: .remove,
                    confirmationToken: stalePlan.confirmationToken
                )
            )
            let plan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
            XCTAssertEqual(plan.stateDatabasePath, state.path)
            XCTAssertEqual(plan.dataPolicy, .remove)

            let interrupted = DistributionInstalledLifecycle(interruptAfter: .stateMigrated)
            XCTAssertThrowsError(
                try interrupted.uninstall(
                    prefix: prefix,
                    dataPolicy: .remove,
                    confirmationToken: plan.confirmationToken
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .after(.stateMigrated)
                )
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)
            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .restoredPriorGeneration)
            XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))
            XCTAssertEqual(try state.schemaVersion(), MigrationRunner.latestSchemaVersion)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)

            let currentPlan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
            let removed = try lifecycle.uninstall(
                prefix: prefix,
                dataPolicy: .remove,
                confirmationToken: currentPlan.confirmationToken
            )
            XCTAssertEqual(removed.dataPolicy, .remove)
            XCTAssertTrue(removed.removedStatePaths.contains(state.path))
            XCTAssertNil(removed.preservedStateDatabasePath)
            XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
        }
    }

    func testRemovePlanBindsStateRevisionAndRejectsStaleStateContent() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "state-revision-plan-artifact",
                version: "0.0.1",
                commit: String(repeating: "2", count: 40)
            )
            let prefix = root.appendingPathComponent("state-revision-plan-prefix", isDirectory: true)
            let stateDirectory = root.appendingPathComponent("state-revision-plan-state", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
            try MigrationRunner().apply(to: state)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle,
                artifact: artifact,
                prefix: prefix,
                stateDatabasePath: state.path
            )

            let stalePlan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
            let stateURL = URL(fileURLWithPath: state.path)
            XCTAssertEqual(stalePlan.stateDatabasePath, state.path)
            XCTAssertTrue(stalePlan.stateDatabaseExists)
            XCTAssertEqual(stalePlan.stateDatabaseSHA256, try fileDigest(stateURL))
            XCTAssertEqual(stalePlan.stateDatabaseBytes, UInt64(try DistributionFileSystem.size(of: stateURL)))
            XCTAssertEqual(stalePlan.stateSchemaVersion, MigrationRunner.latestSchemaVersion)

            let connection = try SQLiteConnection(path: state.path, createIfNeeded: false)
            try connection.run(
                """
                INSERT INTO event_ledger (
                    id, timestamp, severity, type, source, project_id, service_name,
                    runtime_adapter, message, payload_json_redacted
                ) VALUES (?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?)
                """,
                bindings: [
                    .text("uninstall-plan-state-revision"),
                    .text("2026-07-14T20:00:00Z"),
                    .text("info"),
                    .text("distribution.uninstall-plan.test"),
                    .text("distribution-tests"),
                    .text("invalidate the prior uninstall plan"),
                    .text("{}")
                ]
            )
            try connection.close()

            XCTAssertThrowsError(
                try lifecycle.uninstall(
                    prefix: prefix,
                    dataPolicy: .remove,
                    confirmationToken: stalePlan.confirmationToken
                )
            ) { error in
                guard case let DistributionError.lifecycleFailed(message) = error else {
                    return XCTFail("Expected lifecycle failure, received \(error)")
                }
                XCTAssertTrue(message.contains("exact current uninstall-plan confirmation token"))
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)
            let currentPlan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
            XCTAssertNotEqual(currentPlan.confirmationToken, stalePlan.confirmationToken)
            XCTAssertNotEqual(currentPlan.stateDatabaseSHA256, stalePlan.stateDatabaseSHA256)
            _ = try lifecycle.uninstall(
                prefix: prefix,
                dataPolicy: .remove,
                confirmationToken: currentPlan.confirmationToken
            )
        }
    }

    func testRemoveDataRefusesInstallationWithoutBoundStatePath() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "unbound-remove-artifact",
                version: "0.0.1",
                commit: String(repeating: "3", count: 40)
            )
            let prefix = root.appendingPathComponent("unbound-remove-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            let installed = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)

            XCTAssertThrowsError(
                try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
            ) { error in
                guard case let DistributionError.lifecycleFailed(message) = error else {
                    return XCTFail("Expected lifecycle failure, received \(error)")
                }
                XCTAssertTrue(message.contains("installation-bound state database"))
            }
            XCTAssertThrowsError(
                try lifecycle.uninstall(
                    prefix: prefix,
                    dataPolicy: .remove,
                    confirmationToken: String(repeating: "a", count: 64)
                )
            ) { error in
                guard case let DistributionError.lifecycleFailed(message) = error else {
                    return XCTFail("Expected lifecycle failure, received \(error)")
                }
                XCTAssertTrue(message.contains("installation-bound state database"))
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).status, installed)
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testPreservePlanDoesNotMutateBoundSQLiteFiles() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "preserve-plan-artifact",
                version: "0.0.1",
                commit: String(repeating: "4", count: 40)
            )
            let prefix = root.appendingPathComponent("preserve-plan-prefix", isDirectory: true)
            let stateDirectory = root.appendingPathComponent("preserve-plan-state", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
            try MigrationRunner().apply(to: state)
            try EventLedger(store: state).append([
                EventRecord(
                    id: "preserve-plan-state",
                    timestamp: "2026-07-14T20:00:00Z",
                    severity: .info,
                    type: "distribution.uninstall.plan",
                    source: "distribution-tests",
                    projectID: nil,
                    serviceName: nil,
                    runtimeAdapter: nil,
                    message: "preserve plan must not checkpoint state",
                    payloadJSONRedacted: "{}"
                )
            ])
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle,
                artifact: artifact,
                prefix: prefix,
                stateDatabasePath: state.path
            )
            let before = try regularFileContents(in: stateDirectory)

            let plan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .preserve)

            XCTAssertEqual(plan.dataPolicy, .preserve)
            XCTAssertTrue(plan.stateDatabaseExists)
            XCTAssertNil(plan.stateDatabaseSHA256)
            XCTAssertNil(plan.stateDatabaseBytes)
            XCTAssertNil(plan.stateSchemaVersion)
            XCTAssertEqual(try regularFileContents(in: stateDirectory), before)
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testLifecycleEvidenceUsesStrictUpgradeAndVerifiedRollback() throws {
        try withTemporaryRoot { root in
            _ = try makeVerifiedArtifact(
                root: root,
                name: "evidence-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            _ = try makeVerifiedArtifact(
                root: root,
                name: "evidence-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent(
                "hostwright-dist-evidence-prefix",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let sentinel = prefix.appendingPathComponent("operator-sentinel")
            try Data("keep".utf8).write(to: sentinel, options: .withoutOverwriting)
            let reportURL = root.appendingPathComponent("lifecycle-evidence.json")
            let report = try DistributionLifecycleRunner().run(
                baselineDirectory: root.appendingPathComponent("evidence-baseline"),
                candidateDirectory: root.appendingPathComponent("evidence-candidate"),
                prefix: prefix,
                reportURL: reportURL
            )
            XCTAssertEqual(report.schemaVersion, 2)
            XCTAssertEqual(
                report.stages.map(\.identifier),
                ["install", "upgrade", "rollback", "uninstall"]
            )
            XCTAssertTrue(report.stages.allSatisfy { $0.status == .passed })
            XCTAssertEqual(report.evidence.cleanup.status, .succeeded)
            XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "keep")
            XCTAssertEqual(try DistributionFileSystem.mode(of: reportURL), 0o600)

            let duplicateStageReport = DistributionLifecycleReport(
                baselineCommit: report.baselineCommit,
                candidateCommit: report.candidateCommit,
                prefix: report.prefix,
                stages: report.stages + [report.stages[0]],
                preservedPaths: report.preservedPaths,
                evidence: report.evidence
            )
            XCTAssertThrowsError(try duplicateStageReport.validate())
        }
    }

    func testPreCancelledLifecycleMutationsCreateNoEffectsAndPreserveInstallation() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "cancelled-artifact",
                version: "0.0.1",
                commit: String(repeating: "f", count: 40)
            )
            let prefix = root.appendingPathComponent("cancelled-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let cancellation = SecureSubprocessCancellation()
            cancellation.cancel()
            XCTAssertThrowsError(
                try DistributionInstalledLifecycle().install(
                    artifact: artifact,
                    prefix: prefix,
                    cancellation: cancellation
                )
            ) { error in
                guard case DistributionError.commandCancelled = error else {
                    return XCTFail("Expected cancellation, received \(error)")
                }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])

            let lifecycle = DistributionInstalledLifecycle()
            let status = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)
            XCTAssertThrowsError(
                try lifecycle.uninstall(
                    prefix: prefix,
                    dataPolicy: .preserve,
                    cancellation: cancellation
                )
            ) { error in
                guard case DistributionError.commandCancelled = error else {
                    return XCTFail("Expected cancellation, received \(error)")
                }
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).status, status)
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testRejectedInitialInstallRemovesNewLifecycleFoundation() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "rejected-install-artifact",
                version: "0.0.1",
                commit: baselineCommit
            )
            let prefix = root.appendingPathComponent("rejected-install-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let bin = prefix.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
            let unmanaged = bin.appendingPathComponent("hostwright")
            try Data("operator-owned\n".utf8).write(to: unmanaged, options: .withoutOverwriting)

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle().install(artifact: artifact, prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch("bin/hostwright")
                )
            }
            XCTAssertEqual(try String(contentsOf: unmanaged, encoding: .utf8), "operator-owned\n")
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: prefix.path),
                ["bin"]
            )
        }
    }

    func testIntentAndCanonicalStageFailuresLeaveNoOrphanTransaction() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "intent-order-artifact",
                version: "0.0.1",
                commit: String(repeating: "5", count: 40)
            )
            let prefix = root.appendingPathComponent("intent-order-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(interruptAfter: .intentRecorded)
                    .install(artifact: artifact, prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .after(.intentRecorded)
                )
            }
            let transactionRoot = prefix.appendingPathComponent(
                "\(DistributionLayout.lifecycleDirectoryName)/\(DistributionLayout.lifecycleTransactionsDirectoryName)",
                isDirectory: true
            )
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: transactionRoot.path),
                []
            )
            XCTAssertEqual(
                try DistributionInstalledLifecycle().recover(prefix: prefix).action,
                .removedInterruptedInitialInstall
            )

            let installed = try DistributionInstalledLifecycle().install(
                artifact: artifact,
                prefix: prefix
            )
            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    interruptAfter: nil,
                    interruptAfterCanonicalStageWriteFor:
                        DistributionLayout.lifecycleJournalFileName
                ).install(
                    artifact: artifact,
                    prefix: prefix,
                    requiredOperation: .repair
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .afterCanonicalStageSynced(DistributionLayout.lifecycleJournalFileName)
                )
            }
            let journalStage = prefix.appendingPathComponent(
                "\(DistributionLayout.lifecycleDirectoryName)/.\(DistributionLayout.lifecycleJournalFileName).next"
            )
            XCTAssertTrue(DistributionFileSystem.entryExists(journalStage))
            let lifecycle = DistributionInstalledLifecycle()
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)
            XCTAssertThrowsError(
                try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .preserve)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .lifecycleFailed(
                        "an incomplete canonical lifecycle write requires hostwright-dist recover before uninstall planning"
                    )
                )
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o644],
                ofItemAtPath: journalStage.path
            )
            XCTAssertThrowsError(try lifecycle.recover(prefix: prefix)) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .installOwnershipMismatch(journalStage.lastPathComponent)
                )
            }
            XCTAssertTrue(DistributionFileSystem.entryExists(journalStage))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: journalStage.path
            )
            let unrelatedStage = journalStage.deletingLastPathComponent()
                .appendingPathComponent(".operator-owned.next")
            try DistributionFileSystem.writeNewFile(
                Data("operator-owned\n".utf8),
                to: unrelatedStage,
                mode: 0o600
            )
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: transactionRoot.path),
                []
            )
            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .noAction)
            XCTAssertEqual(recovered.status, installed)
            XCTAssertFalse(DistributionFileSystem.entryExists(journalStage))
            XCTAssertTrue(DistributionFileSystem.entryExists(unrelatedStage))
            try FileManager.default.removeItem(at: unrelatedStage)
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testStatusCanonicalStageRecoversExactPriorGeneration() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "canonical-status-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "canonical-status-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("canonical-status-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline, prefix: prefix)
            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            let prior = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)
            let lifecycleRoot = prefix.appendingPathComponent(
                DistributionLayout.lifecycleDirectoryName,
                isDirectory: true
            )
            let statusURL = lifecycleRoot.appendingPathComponent(
                DistributionLayout.lifecycleStatusFileName
            )
            let manifestURL = prefix.appendingPathComponent(
                DistributionLayout.installManifestFileName
            )
            let executableURL = prefix.appendingPathComponent("bin/hostwright")
            let priorStatus = try Data(contentsOf: statusURL)
            let priorManifest = try Data(contentsOf: manifestURL)
            let priorExecutableDigest = try fileDigest(executableURL)

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    interruptAfter: nil,
                    interruptAfterCanonicalStageWriteFor:
                        DistributionLayout.lifecycleStatusFileName
                ).install(artifact: candidate, prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .afterCanonicalStageSynced(DistributionLayout.lifecycleStatusFileName)
                )
            }
            let statusStage = lifecycleRoot.appendingPathComponent(
                ".\(DistributionLayout.lifecycleStatusFileName).next"
            )
            XCTAssertTrue(DistributionFileSystem.entryExists(statusStage))
            XCTAssertEqual(try Data(contentsOf: statusURL), priorStatus)
            let pending = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(pending.readiness, .recoveryRequired)
            XCTAssertEqual(pending.status, prior)
            XCTAssertEqual(pending.pendingOperation?.checkpoint, .verifying)

            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .restoredPriorGeneration)
            XCTAssertEqual(recovered.status, prior)
            XCTAssertFalse(DistributionFileSystem.entryExists(statusStage))
            XCTAssertEqual(try Data(contentsOf: statusURL), priorStatus)
            XCTAssertEqual(try Data(contentsOf: manifestURL), priorManifest)
            XCTAssertEqual(try fileDigest(executableURL), priorExecutableDigest)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testRecoveryRestoresPriorGenerationWhenStatusWriteOutrunsJournalCheckpoint() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "status-window-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "status-window-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("status-window-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline, prefix: prefix)
            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            let prior = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)

            let interrupted = DistributionInstalledLifecycle(
                interruptAfter: nil,
                interruptAfterStatusWrite: true
            )
            XCTAssertThrowsError(try installWithPreparedState(lifecycle: interrupted, artifact: candidate, prefix: prefix)) {
                XCTAssertEqual(
                    $0 as? DistributionLifecycleInterruption,
                    .afterStatusWriteBeforeJournal
                )
            }
            let pending = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(pending.readiness, .recoveryRequired)
            XCTAssertEqual(pending.pendingOperation?.checkpoint, .verifying)
            XCTAssertEqual(pending.status?.installedManifest.packageVersion, "0.0.2-dev")

            let recovery = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovery.action, .restoredPriorGeneration)
            XCTAssertEqual(recovery.status, prior)
            let ready = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(ready.readiness, .ready)
            XCTAssertEqual(ready.status, prior)
            XCTAssertEqual(
                try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]),
                "0.0.1\n"
            )
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testInterruptedInitialStatusPublicationRemovesLifecycleFoundationOnRecovery() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "initial-status-window-artifact",
                version: "0.0.1",
                commit: baselineCommit
            )
            let prefix = root.appendingPathComponent("initial-status-window-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let interrupted = DistributionInstalledLifecycle(
                interruptAfter: nil,
                interruptAfterStatusWrite: true
            )

            XCTAssertThrowsError(try installWithPreparedState(lifecycle: interrupted, artifact: artifact, prefix: prefix)) {
                XCTAssertEqual(
                    $0 as? DistributionLifecycleInterruption,
                    .afterStatusWriteBeforeJournal
                )
            }
            let lifecycle = DistributionInstalledLifecycle()
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)

            let recovery = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovery.action, .removedInterruptedInitialInstall)
            XCTAssertNil(recovery.status)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .notInstalled)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
        }
    }

    func testCompensationCanResumeAfterPartialPayloadRestore() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "resumable-compensation-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "resumable-compensation-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("resumable-compensation-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline, prefix: prefix)
            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(interruptAfter: .payloadPublished)
                    .install(artifact: candidate, prefix: prefix)
            ) { error in
                XCTAssertEqual(error as? DistributionLifecycleInterruption, .after(.payloadPublished))
            }

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    interruptAfter: nil,
                    interruptAfterCompensationRestoreCount: 1
                ).recover(prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .afterCompensationFilesRestored(1)
                )
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)

            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .restoredPriorGeneration)
            XCTAssertEqual(recovered.status?.installedManifest.packageVersion, "0.0.1")
            XCTAssertEqual(
                try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]),
                "0.0.1\n"
            )
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testCompensationPublishedRecoveryFinalizesAfterTransactionRemoval() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "compensation-finalization-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "compensation-finalization-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("compensation-finalization-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline, prefix: prefix)
            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            let installed = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)
            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(interruptAfter: .payloadPublished)
                    .install(artifact: candidate, prefix: prefix)
            ) { error in
                XCTAssertEqual(error as? DistributionLifecycleInterruption, .after(.payloadPublished))
            }
            let interrupted = try lifecycle.inspect(prefix: prefix)
            let operationID = try XCTUnwrap(interrupted.pendingOperation?.operationID)

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    interruptAfter: nil,
                    interruptAfterCompensationTransactionRemoved: true
                ).recover(prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .afterCompensationTransactionRemoved
                )
            }
            let compensationPublished = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(compensationPublished.readiness, .recoveryRequired)
            XCTAssertEqual(compensationPublished.pendingOperation?.checkpoint, .compensationPublished)
            let transaction = prefix.appendingPathComponent(
                "\(DistributionLayout.lifecycleDirectoryName)/\(DistributionLayout.lifecycleTransactionsDirectoryName)/\(operationID)",
                isDirectory: true
            )
            XCTAssertFalse(DistributionFileSystem.entryExists(transaction))

            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .restoredPriorGeneration)
            XCTAssertEqual(recovered.status, installed)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)
            XCTAssertEqual(
                try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]),
                "0.0.1\n"
            )
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testCommittedRepairRecoveryCompletesAfterTransactionCleanupInterruption() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "repair-finalization-artifact",
                version: "0.0.1",
                commit: baselineCommit
            )
            let prefix = root.appendingPathComponent("repair-finalization-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    interruptAfter: nil,
                    interruptAfterPublishedTransactionCleanup: true
                ).install(artifact: artifact, prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .afterPublishedTransactionCleanup
                )
            }
            let pending = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(pending.readiness, .recoveryRequired)
            XCTAssertEqual(pending.pendingOperation?.operation, .repair)
            XCTAssertEqual(pending.pendingOperation?.checkpoint, .statusPublished)
            XCTAssertEqual(pending.status?.generation, 2)

            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .completedPublishedGeneration)
            XCTAssertEqual(recovered.status?.generation, 2)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
        }
    }

    func testEveryUninstallRemovalCheckpointRestoresManagedPayloadAndState() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "uninstall-checkpoint-artifact",
                version: "0.0.1",
                commit: String(repeating: "1", count: 40)
            )
            let checkpoints: [DistributionLifecycleCheckpoint] = [
                .intentRecorded,
                .priorPayloadBackedUp,
                .stateBackedUp,
                .payloadPublishing,
                .payloadPublished,
                .stateMigrating,
                .stateMigrated,
                .statusPublished
            ]
            for (index, checkpoint) in checkpoints.enumerated() {
                let prefix = root.appendingPathComponent(
                    "uninstall-checkpoint-prefix-\(index)",
                    isDirectory: true
                )
                let stateDirectory = root.appendingPathComponent(
                    "uninstall-checkpoint-state-\(index)",
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(
                    at: stateDirectory,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
                let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
                try MigrationRunner().apply(to: state)
                let lifecycle = DistributionInstalledLifecycle()
                let installed = try installWithPreparedState(lifecycle: lifecycle,
                    artifact: artifact,
                    prefix: prefix,
                    stateDatabasePath: state.path
                )
                let plan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)

                XCTAssertThrowsError(
                    try DistributionInstalledLifecycle(interruptAfter: checkpoint).uninstall(
                        prefix: prefix,
                        dataPolicy: .remove,
                        confirmationToken: plan.confirmationToken
                    ),
                    checkpoint.rawValue
                ) { error in
                    XCTAssertEqual(
                        error as? DistributionLifecycleInterruption,
                        .after(checkpoint),
                        checkpoint.rawValue
                    )
                }
                XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)
                let recovery = try lifecycle.recover(prefix: prefix)
                if checkpoint == .statusPublished {
                    XCTAssertEqual(recovery.action, .completedUninstall)
                    XCTAssertNil(recovery.status)
                    XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .notInstalled)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
                } else {
                    XCTAssertEqual(recovery.action, .restoredPriorGeneration, checkpoint.rawValue)
                    XCTAssertEqual(recovery.status, installed, checkpoint.rawValue)
                    XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: state.path), checkpoint.rawValue)
                    XCTAssertEqual(try state.schemaVersion(), MigrationRunner.latestSchemaVersion)
                    XCTAssertEqual(
                        try runInstalled(prefix.appendingPathComponent("bin/hostwright"), arguments: ["--version"]),
                        "0.0.1\n"
                    )
                    _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
                }
            }
        }
    }

    func testCommittedUninstallRecoversAfterRollbackTransactionsAreRemoved() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "uninstall-finalization-artifact",
                version: "0.0.1",
                commit: baselineCommit
            )
            let prefix = root.appendingPathComponent("uninstall-finalization-prefix", isDirectory: true)
            let stateDirectory = root.appendingPathComponent("uninstall-finalization-state", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
            try MigrationRunner().apply(to: state)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle,
                artifact: artifact,
                prefix: prefix,
                stateDatabasePath: state.path
            )
            let plan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)

            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    interruptAfter: nil,
                    interruptAfterUninstallTransactionsRemoved: true
                ).uninstall(
                    prefix: prefix,
                    dataPolicy: .remove,
                    confirmationToken: plan.confirmationToken
                )
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .afterUninstallTransactionsRemoved
                )
            }
            let pending = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(pending.readiness, .recoveryRequired)
            XCTAssertEqual(pending.pendingOperation?.checkpoint, .statusPublished)
            XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))

            let recovered = try lifecycle.recover(prefix: prefix)
            XCTAssertEqual(recovered.action, .completedUninstall)
            XCTAssertNil(recovered.status)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .notInstalled)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
        }
    }

    func testUninstallResultOmitsCreatedDirectoryPreservedForUnmanagedContent() throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(
                root: root,
                name: "uninstall-result-artifact",
                version: "0.0.1",
                commit: baselineCommit
            )
            let prefix = root.appendingPathComponent("uninstall-result-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: artifact, prefix: prefix)
            let unmanaged = prefix.appendingPathComponent("bin/operator-tool")
            try Data("operator-owned\n".utf8).write(to: unmanaged, options: .withoutOverwriting)

            let result = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)

            XCTAssertFalse(result.removedPaths.contains("bin"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: unmanaged.path))
            XCTAssertEqual(try String(contentsOf: unmanaged, encoding: .utf8), "operator-owned\n")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), ["bin"])
        }
    }

    func testUnavailableRootGUIDomainIsAbsentOnlyWithoutOwnershipRecord() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "root-domain-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "root-domain-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("root-domain-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let service = DistributionManagedLaunchdServiceConfiguration(
                domain: "gui/0",
                label: "dev.hostwright.root-domain-tests.\(UUID().uuidString.lowercased())",
                propertyListURL: root.appendingPathComponent("root-domain-service.plist")
            )
            let lifecycle = DistributionInstalledLifecycle(managedService: service)

            let installed = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline, prefix: prefix)
            XCTAssertEqual(installed.service, .notInstalled)
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .ready)

            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)

            let config = root.appendingPathComponent("hostwright.yaml")
            try Data("services: {}\n".utf8).write(to: config, options: .withoutOverwriting)
            try writeManagedServicePropertyList(
                service,
                executable: prefix.appendingPathComponent("bin/hostwrightd"),
                config: config
            )
            let before = try regularFileTreeContents(in: prefix)

            XCTAssertThrowsError(
                try lifecycle.install(artifact: candidate, prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionError,
                    .commandFailed("inspect exact managed Hostwright service", 125)
                )
            }
            XCTAssertEqual(try regularFileTreeContents(in: prefix), before)

            try FileManager.default.removeItem(at: service.propertyListURL)
            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
        }
    }

    func testExactExistingLaunchdServiceIsStoppedReplacedRestoredAndRecovered() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "service-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "service-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("service-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let label = "dev.hostwright.lifecycle-tests.\(UUID().uuidString.lowercased())"
            let service = DistributionManagedLaunchdServiceConfiguration(
                domain: "gui/\(geteuid())",
                label: label,
                propertyListURL: root.appendingPathComponent("managed-service.plist")
            )
            let lifecycle = DistributionInstalledLifecycle(managedService: service)
            _ = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline, prefix: prefix)

            let config = root.appendingPathComponent("hostwright.yaml")
            try Data("services: {}\n".utf8).write(to: config, options: .withoutOverwriting)
            try writeManagedServicePropertyList(
                service,
                executable: prefix.appendingPathComponent("bin/hostwrightd"),
                config: config
            )
            try launchManagedService(service)
            defer {
                do { try stopManagedServiceIfLoaded(service) }
                catch { XCTFail("managed lifecycle fixture cleanup failed: \(error)") }
            }
            try waitForServiceVersion("0.0.1", config: config)

            let upgraded = try installWithPreparedState(lifecycle: lifecycle, artifact: candidate, prefix: prefix)
            XCTAssertEqual(upgraded.service, .running)
            try waitForServiceVersion("0.0.2-dev", config: config)

            let rolledBack = try lifecycle.rollback(prefix: prefix)
            XCTAssertEqual(rolledBack.service, .running)
            try waitForServiceVersion("0.0.1", config: config)

            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    managedService: service,
                    interruptAfter: .serviceStopped
                ).install(artifact: candidate, prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .after(.serviceStopped)
                )
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)
            XCTAssertEqual(try lifecycle.recover(prefix: prefix).action, .restoredPriorGeneration)
            try waitForServiceVersion("0.0.1", config: config)

            try prepareFixtureState(lifecycle: lifecycle, prefix: prefix)
            XCTAssertThrowsError(
                try DistributionInstalledLifecycle(
                    managedService: service,
                    interruptAfter: .serviceRestored
                ).install(artifact: candidate, prefix: prefix)
            ) { error in
                XCTAssertEqual(
                    error as? DistributionLifecycleInterruption,
                    .after(.serviceRestored)
                )
            }
            XCTAssertEqual(try lifecycle.inspect(prefix: prefix).readiness, .recoveryRequired)
            XCTAssertEqual(try lifecycle.recover(prefix: prefix).action, .restoredPriorGeneration)
            try waitForServiceVersion("0.0.1", config: config)

            _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
            XCTAssertFalse(try isManagedServiceLoaded(service))
            XCTAssertTrue(FileManager.default.fileExists(atPath: service.propertyListURL.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
        }
    }

    func testManagedServiceSymlinkExecutableIsRejectedBeforeLifecycleMutation() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "service-symlink-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "service-symlink-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let prefix = root.appendingPathComponent("service-symlink-prefix", isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let service = DistributionManagedLaunchdServiceConfiguration(
                domain: "gui/\(geteuid())",
                label: "dev.hostwright.lifecycle-tests.\(UUID().uuidString.lowercased())",
                propertyListURL: root.appendingPathComponent("managed-service-symlink.plist")
            )
            let lifecycle = DistributionInstalledLifecycle(managedService: service)
            let installed = try installWithPreparedState(lifecycle: lifecycle, artifact: baseline, prefix: prefix)
            let executableLink = root.appendingPathComponent("hostwrightd-link")
            try FileManager.default.createSymbolicLink(
                at: executableLink,
                withDestinationURL: prefix.appendingPathComponent("bin/hostwrightd")
            )
            let config = root.appendingPathComponent("hostwright.yaml")
            try Data("services: {}\n".utf8).write(to: config, options: .withoutOverwriting)
            try writeManagedServicePropertyList(
                service,
                executable: executableLink,
                config: config
            )

            XCTAssertThrowsError(try installWithPreparedState(lifecycle: lifecycle, artifact: candidate, prefix: prefix)) { error in
                guard case .lifecycleFailed(let message) = error as? DistributionError else {
                    return XCTFail("expected exact managed-service path refusal, got \(error)")
                }
                XCTAssertTrue(message.contains("exact managed daemon path"))
            }
            let inspection = try lifecycle.inspect(prefix: prefix)
            XCTAssertEqual(inspection.readiness, .ready)
            XCTAssertEqual(
                inspection.status?.installedManifest.sourceCommit,
                installed.installedManifest.sourceCommit
            )
            XCTAssertEqual(inspection.status?.installedManifest.packageVersion, "0.0.1")
        }
    }

    func testCancellationAtInstallUpgradeRepairAndUninstallCheckpointsRecoversExactly() throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(
                root: root,
                name: "cancellation-baseline",
                version: "0.0.1",
                commit: baselineCommit
            )
            let candidate = try makeVerifiedArtifact(
                root: root,
                name: "cancellation-candidate",
                version: "0.0.2-dev",
                commit: candidateCommit
            )
            let lifecycle = DistributionInstalledLifecycle()
            let transitionCheckpoints: [DistributionLifecycleCheckpoint] = [
                .intentRecorded,
                .payloadStaged,
                .priorPayloadBackedUp,
                .stateBackedUp,
                .payloadPublishing,
                .payloadPublished,
                .stateMigrating,
                .stateMigrated,
                .verifying,
                .statusPublished
            ]

            for checkpoint in transitionCheckpoints where checkpoint != .priorPayloadBackedUp
                && checkpoint != .stateBackedUp {
                let prefix = root.appendingPathComponent(
                    "cancel-install-\(checkpoint.rawValue)",
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
                let cancellation = SecureSubprocessCancellation()
                XCTAssertThrowsError(
                    try DistributionInstalledLifecycle(cancelAfter: checkpoint).install(
                        artifact: baseline,
                        prefix: prefix,
                        cancellation: cancellation
                    )
                ) { self.assertCommandCancelled($0, checkpoint: checkpoint) }
                if try lifecycle.inspect(prefix: prefix).readiness == .recoveryRequired {
                    _ = try lifecycle.recover(prefix: prefix)
                }
                if try lifecycle.inspect(prefix: prefix).readiness == .ready {
                    _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
            }

            for checkpoint in transitionCheckpoints {
                let prefix = root.appendingPathComponent(
                    "cancel-upgrade-\(checkpoint.rawValue)",
                    isDirectory: true
                )
                let stateDirectory = root.appendingPathComponent(
                    "cancel-upgrade-state-\(checkpoint.rawValue)",
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: false)
                let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
                try MigrationRunner().apply(to: state, throughVersion: 6)
                _ = try installWithPreparedState(lifecycle: lifecycle,
                    artifact: baseline,
                    prefix: prefix,
                    stateDatabasePath: state.path
                )
                let cancellation = SecureSubprocessCancellation()
                XCTAssertThrowsError(
                    try DistributionInstalledLifecycle(cancelAfter: checkpoint).install(
                        artifact: candidate,
                        prefix: prefix,
                        stateDatabasePath: state.path,
                        cancellation: cancellation
                    )
                ) { self.assertCommandCancelled($0, checkpoint: checkpoint) }
                if try lifecycle.inspect(prefix: prefix).readiness == .recoveryRequired {
                    _ = try lifecycle.recover(prefix: prefix)
                }
                let status = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)
                XCTAssertEqual(
                    status.installedManifest.packageVersion,
                    checkpoint == .statusPublished ? "0.0.2-dev" : "0.0.1"
                )
                _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
            }

            for checkpoint in transitionCheckpoints {
                let prefix = root.appendingPathComponent(
                    "cancel-repair-\(checkpoint.rawValue)",
                    isDirectory: true
                )
                let stateDirectory = root.appendingPathComponent(
                    "cancel-repair-state-\(checkpoint.rawValue)",
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: false)
                let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
                try MigrationRunner().apply(to: state)
                _ = try installWithPreparedState(lifecycle: lifecycle,
                    artifact: baseline,
                    prefix: prefix,
                    stateDatabasePath: state.path
                )
                let cancellation = SecureSubprocessCancellation()
                XCTAssertThrowsError(
                    try DistributionInstalledLifecycle(cancelAfter: checkpoint).install(
                        artifact: baseline,
                        prefix: prefix,
                        stateDatabasePath: state.path,
                        cancellation: cancellation
                    )
                ) { self.assertCommandCancelled($0, checkpoint: checkpoint) }
                if try lifecycle.inspect(prefix: prefix).readiness == .recoveryRequired {
                    _ = try lifecycle.recover(prefix: prefix)
                }
                let status = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)
                XCTAssertEqual(status.generation, checkpoint == .statusPublished ? 2 : 1)
                _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
            }

            let uninstallCheckpoints: [DistributionLifecycleCheckpoint] = [
                .intentRecorded,
                .priorPayloadBackedUp,
                .stateBackedUp,
                .payloadPublishing,
                .payloadPublished,
                .stateMigrating,
                .stateMigrated,
                .statusPublished
            ]
            for checkpoint in uninstallCheckpoints {
                let prefix = root.appendingPathComponent(
                    "cancel-uninstall-\(checkpoint.rawValue)",
                    isDirectory: true
                )
                let stateDirectory = root.appendingPathComponent(
                    "cancel-uninstall-state-\(checkpoint.rawValue)",
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: false)
                let state = SQLiteStateStore(path: stateDirectory.appendingPathComponent("state.sqlite").path)
                try MigrationRunner().apply(to: state)
                _ = try installWithPreparedState(lifecycle: lifecycle,
                    artifact: baseline,
                    prefix: prefix,
                    stateDatabasePath: state.path
                )
                let plan = try lifecycle.uninstallPlan(prefix: prefix, dataPolicy: .remove)
                let cancellation = SecureSubprocessCancellation()
                XCTAssertThrowsError(
                    try DistributionInstalledLifecycle(cancelAfter: checkpoint).uninstall(
                        prefix: prefix,
                        dataPolicy: .remove,
                        confirmationToken: plan.confirmationToken,
                        cancellation: cancellation
                    )
                ) { self.assertCommandCancelled($0, checkpoint: checkpoint) }
                if try lifecycle.inspect(prefix: prefix).readiness == .recoveryRequired {
                    _ = try lifecycle.recover(prefix: prefix)
                }
                if try lifecycle.inspect(prefix: prefix).readiness == .ready {
                    _ = try lifecycle.uninstall(prefix: prefix, dataPolicy: .preserve)
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prefix.path), [])
            }
        }
    }

    private struct CompensatedOwnerStateFixture {
        let descriptor: DistributionOwnerStateSessionDescriptor
        let receipt: DistributionOwnerStateReceipt
        let journal: DistributionOwnerStateOperationJournal
        let journalURL: URL
        let service: StateUpgradeService
        let trail: TamperEvidentAuditTrail

        func validate(receipt: DistributionOwnerStateReceipt? = nil,
            journal: DistributionOwnerStateOperationJournal? = nil) throws {
            try DistributionOwnerStateSessionService.validateCompensationReceipt(receipt ?? self.receipt,
                descriptor: descriptor, journal: journal ?? self.journal, service: service)
        }
    }

    private func withCompensatedOwnerStateFixture(_ body: (CompensatedOwnerStateFixture) throws -> Void) throws {
        try withTemporaryRoot { root in
            let artifact = try makeVerifiedArtifact(root: root, name: "compensation-owner",
                version: "0.0.2-rc.1", commit: baselineCommit)
            let prefix = root.appendingPathComponent("compensation-prefix")
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
            let lifecycle = DistributionInstalledLifecycle()
            let status = try lifecycle.install(artifact: artifact, prefix: prefix)
            _ = try lifecycle.exportStatePreparationChallenge(prefix: prefix)
            let stateRoot = root.appendingPathComponent("owner-state")
            try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let resolution = try HostwrightLocalPathResolver.resolve(
                explicitStateDatabasePath: stateRoot.appendingPathComponent("state.sqlite").path,
                homeDirectory: root.path, environment: [:])
            let configuration = StateStoreConfiguration(localPathResolution: resolution)
            let store = SQLiteStateStore(configuration: configuration)
            try store.migrate()
            let original = try lifecycle.prepareOwnerStateReceipt(prefix: prefix, configuration: configuration,
                requireEmptyIdentityAuthority: true)
            let file = try XCTUnwrap(status.installedManifest.files.first { $0.path == "bin/hostwright-dist" })
            let descriptor = DistributionOwnerStateSessionDescriptor(schemaVersion: 1,
                operationID: UUID().uuidString.lowercased(), receipt: original,
                fromGeneration: status.generation, toGeneration: status.generation + 1,
                fromManifest: status.installedManifest, toManifest: status.installedManifest,
                helperPath: prefix.appendingPathComponent(file.path).path, helperSHA256: file.sha256,
                helperIdentity: CodeIdentity(teamIdentifier: "993YC3JY4Q", signingIdentifier: "hostwright-dist",
                    codeDirectoryHash: String(repeating: "a", count: 64), validationMode: .installedRequirement))
            let trail = TamperEvidentAuditTrail(store: store, keyStore: InMemoryAuditSigningKeyStore())
            _ = try trail.append(AuditAppendInput(subjectID: "owner", requestID: "compensated",
                action: .operation, outcome: "accepted", reasonCode: "accepted",
                payloadDigest: "sha256:" + String(repeating: "a", count: 64)))
            let service = StateUpgradeService(store: store)
            let receipt = try lifecycle.refreshOwnerSessionReceipt(descriptor: descriptor,
                revision: XCTUnwrap(service.verifiedRevision()), prior: true)
            let journal = DistributionOwnerStateOperationJournal(schemaVersion: 1,
                descriptorSHA256: try descriptor.digest, descriptor: descriptor, snapshot: nil, checkpoint: "committed")
            let operation = URL(fileURLWithPath: resolution.layout.runtimeDirectory)
                .appendingPathComponent("distribution-state/\(status.installationID)/\(descriptor.operationID)")
            try FileManager.default.createDirectory(at: operation, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let journalURL = operation.appendingPathComponent("owner-journal-v1.json")
            try DistributionJSON.encode(journal).write(to: journalURL, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)
            try body(CompensatedOwnerStateFixture(descriptor: descriptor, receipt: receipt,
                journal: journal, journalURL: journalURL, service: service, trail: trail))
        }
    }

    private struct TerminalOwnerStateFixture {
        let prior: DistributionInstallationStatus
        let current: DistributionInstallationStatus
        let journal: DistributionLifecycleJournal
        let receipt: DistributionOwnerStateReceipt

        func proof(journal: DistributionLifecycleJournal? = nil, status: DistributionInstallationStatus? = nil,
                   receipt: DistributionOwnerStateReceipt? = nil) throws -> DistributionTerminalCleanup {
            let selectedJournal = journal ?? self.journal
            let dispositions = DistributionTerminalCleanup.dispositions(selectedJournal)
            return DistributionTerminalCleanup(schemaVersion: 1, journal: selectedJournal,
                completedStatus: status ?? current,
                adoptedOwnerReceiptSHA256: DistributionHash.sha256(data: try DistributionJSON.encode(receipt ?? self.receipt)),
                originalDescriptorSHA256: selectedJournal.ownerStateDescriptorSHA256!,
                deleteTransactionRelativePaths: dispositions.delete, retainTransactionRelativePaths: dispositions.retain)
        }

        func journal(snapshot: DistributionStateSnapshotRecord?) -> DistributionLifecycleJournal {
            DistributionLifecycleJournal(operationID: journal.operationID, operation: journal.operation,
                checkpoint: journal.checkpoint, prefix: journal.prefix,
                transactionRelativePath: journal.transactionRelativePath, fromManifest: journal.fromManifest,
                toManifest: journal.toManifest, stateSnapshot: snapshot, serviceBefore: journal.serviceBefore,
                dataPolicy: journal.dataPolicy, startedAt: journal.startedAt, priorStatus: prior,
                ownerStateDescriptorSHA256: journal.ownerStateDescriptorSHA256)
        }

        func status(stateDatabasePath: String) -> DistributionInstallationStatus {
            DistributionInstallationStatus(installationID: current.installationID, generation: current.generation,
                prefix: current.prefix, installedManifest: current.installedManifest, stateDatabasePath: stateDatabasePath,
                service: current.service, rollbackOperationID: current.rollbackOperationID, updatedAt: current.updatedAt)
        }
    }

    private func terminalOwnerReceipt(status: DistributionInstallationStatus, databasePath: String,
                                      ownerUID: UInt32 = geteuid()) throws -> DistributionOwnerStateReceipt {
        let resolution = try HostwrightLocalPathResolver.resolve(explicitStateDatabasePath: databasePath,
            homeDirectory: URL(fileURLWithPath: status.prefix).deletingLastPathComponent().path, environment: [:])
        let configuration = StateStoreConfiguration(localPathResolution: resolution)
        return DistributionOwnerStateReceipt(schemaVersion: 1,
            challenge: DistributionStatePreparationChallenge(schemaVersion: 1, installationID: status.installationID,
                generation: status.generation, prefix: status.prefix,
                installedManifestSHA256: DistributionHash.sha256(data: try DistributionJSON.encode(status.installedManifest))),
            binding: DistributionPreparedStateBinding(schemaVersion: 1, installationID: status.installationID,
                preparedGeneration: status.generation, ownerUID: ownerUID, databasePath: databasePath,
                localPathResolution: resolution, maintenancePaths: try configuration.maintenancePaths()),
            preparedRevision: StateUpgradeRevision(databaseSHA256: String(repeating: "c", count: 64),
                databaseBytes: 225280, stateSchemaVersion: status.generation == 1 ? 7 : 24),
            receiptPath: URL(fileURLWithPath: resolution.layout.runtimeDirectory)
                .appendingPathComponent(".hostwright-owner-binding-\(DistributionHash.sha256(data: Data(status.prefix.utf8))).json").path)
    }

    private func withTerminalOwnerStateFixture(priorStateBound: Bool = false,
        _ body: (TerminalOwnerStateFixture) throws -> Void) throws {
        try withTemporaryRoot { root in
            let baseline = try makeVerifiedArtifact(root: root, name: "terminal-owner-A",
                version: "0.0.2-dev.12", commit: baselineCommit)
            let candidate = try makeVerifiedArtifact(root: root, name: "terminal-owner-B",
                version: "0.0.2-rc.1", commit: candidateCommit)
            let priorManifest = DistributionInstallManifest(schemaVersion: 2,
                artifactID: baseline.manifest.artifactID, sourceCommit: baseline.manifest.sourceCommit,
                packageVersion: baseline.manifest.packageVersion,
                files: baseline.manifest.files.filter { DistributionLayout.legacyTrustedPayloadModesV1[$0.path] != nil },
                createdDirectories: [])
            let targetManifest = DistributionInstallManifest(artifact: candidate.manifest, createdDirectories: [])
            let prefix = root.appendingPathComponent("terminal-owner-prefix")
            let databasePath = root.appendingPathComponent("owner-state/state.sqlite").path
            let installationID = UUID().uuidString.lowercased()
            let operationID = UUID().uuidString.lowercased()
            let prior = DistributionInstallationStatus(installationID: installationID, generation: 1,
                prefix: prefix.path, installedManifest: priorManifest, stateDatabasePath: priorStateBound ? databasePath : nil,
                service: .notInstalled, rollbackOperationID: nil, updatedAt: DistributionTimestamp.string(Date()))
            let current = DistributionInstallationStatus(installationID: installationID, generation: 2,
                prefix: prefix.path, installedManifest: targetManifest, stateDatabasePath: databasePath,
                service: .notInstalled, rollbackOperationID: operationID, updatedAt: DistributionTimestamp.string(Date()))
            let receipt = try terminalOwnerReceipt(status: current, databasePath: databasePath)
            let transaction = "\(DistributionLayout.lifecycleDirectoryName)/\(DistributionLayout.lifecycleTransactionsDirectoryName)/\(operationID)"
            let snapshot = DistributionStateSnapshotRecord(databasePath: databasePath,
                snapshotRelativePath: transaction + "/state/state.sqlite", databaseSHA256: String(repeating: "c", count: 64),
                databaseBytes: 225280, stateSchemaVersion: 7,
                ownerSnapshotPath: URL(fileURLWithPath: receipt.binding.localPathResolution!.layout.runtimeDirectory)
                    .appendingPathComponent("distribution-state/\(installationID)/\(operationID)/state.sqlite").path,
                ownerUID: receipt.binding.ownerUID)
            let journal = DistributionLifecycleJournal(operationID: operationID, operation: .upgrade,
                checkpoint: .statusPublished, prefix: prefix.path, transactionRelativePath: transaction,
                fromManifest: priorManifest, toManifest: targetManifest, stateSnapshot: snapshot,
                serviceBefore: .notInstalled, dataPolicy: .preserve, startedAt: DistributionTimestamp.string(Date()),
                priorStatus: prior, ownerStateDescriptorSHA256: String(repeating: "a", count: 64))
            try body(TerminalOwnerStateFixture(prior: prior, current: current, journal: journal, receipt: receipt))
        }
    }

    private func assertCommandCancelled(
        _ error: Error,
        checkpoint: DistributionLifecycleCheckpoint
    ) {
        guard let distributionError = error as? DistributionError,
              case let .commandCancelled(operation) = distributionError else {
            return XCTFail("expected cancellation at \(checkpoint.rawValue), received \(error)")
        }
        XCTAssertTrue(operation.contains(checkpoint.rawValue))
    }

    private func writeManagedServicePropertyList(
        _ service: DistributionManagedLaunchdServiceConfiguration,
        executable: URL,
        config: URL
    ) throws {
        let object: [String: Any] = [
            "Label": service.label,
            "ProgramArguments": [
                executable.path,
                "--foreground",
                "--config",
                config.path
            ],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Background"
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: object,
            format: .xml,
            options: 0
        )
        try data.write(to: service.propertyListURL, options: .withoutOverwriting)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: service.propertyListURL.path
        )
    }

    private func launchManagedService(
        _ service: DistributionManagedLaunchdServiceConfiguration
    ) throws {
        let runner = DistributionProcessRunner()
        _ = try runner.run(
            executablePath: "/bin/launchctl",
            arguments: ["bootstrap", service.domain, service.propertyListURL.path],
            label: "bootstrap lifecycle test service",
            timeoutSeconds: 30
        )
        _ = try runner.run(
            executablePath: "/bin/launchctl",
            arguments: ["kickstart", "-k", "\(service.domain)/\(service.label)"],
            label: "start lifecycle test service",
            timeoutSeconds: 30
        )
    }

    private func stopManagedServiceIfLoaded(
        _ service: DistributionManagedLaunchdServiceConfiguration
    ) throws {
        guard try isManagedServiceLoaded(service) else { return }
        _ = try DistributionProcessRunner().run(
            executablePath: "/bin/launchctl",
            arguments: ["bootout", "\(service.domain)/\(service.label)"],
            label: "stop lifecycle test service",
            timeoutSeconds: 30
        )
    }

    private func isManagedServiceLoaded(
        _ service: DistributionManagedLaunchdServiceConfiguration
    ) throws -> Bool {
        let result = try SecureSubprocessRunner().run(SecureSubprocessRequest(
            executablePath: "/bin/launchctl",
            arguments: ["print", "\(service.domain)/\(service.label)"],
            environment: SecureSubprocessEnvironment.currentUser,
            timeoutMilliseconds: 10_000,
            maximumStandardOutputBytes: 64 * 1_024,
            maximumStandardErrorBytes: 64 * 1_024
        ))
        switch result.exitStatus {
        case 0: return true
        case 113: return false
        default: throw DistributionError.commandFailed("inspect lifecycle test service", result.exitStatus)
        }
    }

    private func waitForServiceVersion(_ version: String, config: URL) throws {
        let marker = URL(fileURLWithPath: config.path + ".running-version")
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let value = try? String(contentsOf: marker, encoding: .utf8),
               value == "\(version)\n" {
                return
            }
            usleep(50_000)
        }
        XCTFail("managed service did not start expected version \(version)")
    }

    private func makeVerifiedArtifact(
        root: URL,
        name: String,
        version: String,
        commit: String,
        observationalDaemon: Bool = false
    ) throws -> VerifiedDistributionArtifact {
        let fixture = root.appendingPathComponent("fixture-\(name)", isDirectory: true)
        let binary = try compileLifecycleFixture(in: fixture, version: version, observationalDaemon: observationalDaemon)

        let repository = repositoryRoot()
        let output = root.appendingPathComponent(name, isDirectory: true)
        _ = try DistributionAssembler().assemble(
            DistributionAssemblyRequest(
                hostwrightBinary: binary,
                hostwrightControlBinary: binary,
                hostwrightContainerizationHelperBinary: binary,
                hostwrightNetworkHelperBinary: try contractHelperFixture(
                    root: root,
                    name: "hostwright-network-helper",
                    version: "network-helper-protocol-v1"
                ),
                hostwrightNetworkProviderWorkerBinary: try contractHelperFixture(
                    root: root,
                    name: "hostwright-network-provider-worker",
                    version: "network-provider-spi-v1"
                ),
                hostwrightStorageHelperBinary: try storageHelperFixture(
                    root: root,
                    version: LocalStorageProviderContract.providerVersion
                ),
                hostwrightDistributionBinary: binary,
                hostwrightDaemonBinary: binary,
                hostwrightDesktopBinary: binary,
                containerizationAssets: try makeDistributionTestContainerizationAssets(at: fixture),
                exampleManifestFile: repository.appendingPathComponent("examples/single-service/hostwright.yaml"),
                licenseFile: repository.appendingPathComponent("LICENSE"),
                readmeFile: repository.appendingPathComponent("README.md"),
                outputDirectory: output,
                packageVersion: version,
                sourceCommit: commit,
                sourceDirty: true,
                architecture: "arm64",
                inputStageIdentifier: "prebuilt-validation",
                inputStageDetail: "Compiled a real ARM64 lifecycle fixture for upgrade qualification."
            )
        )
        return try DistributionVerifier().verify(
            distributionDirectory: output,
            extractionDirectory: root.appendingPathComponent(
                "hostwright-dist-\(name)-lifecycle-extract",
                isDirectory: true
            )
        )
    }

    private func compileLifecycleFixture(in fixture: URL, version: String, observationalDaemon: Bool = false) throws -> URL {
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        let source = fixture.appendingPathComponent("main.swift")
        let binary = fixture.appendingPathComponent("hostwright-fixture")
        let daemonHelp = observationalDaemon
            ? "hostwrightd --foreground --config <hostwright.yaml>\nThis phase observes, plans, and records daemon loop attempts only.\nIt does not install a launch agent and does not perform unattended runtime mutation."
            : "hostwrightd --foreground --config <hostwright.yaml>\nhostwrightd --service --config <absolute-hostwright.yaml>\nMutations require exact provider capability, ownership, plan confirmation, and durable fencing."
        let program = """
        import Foundation
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--version") {
            print("\(version)")
        } else if arguments.contains("--help") {
            print(\(String(reflecting: daemonHelp)))
        } else if arguments.count == 3,
                  arguments[0] == "--foreground",
                  arguments[1] == "--config" {
            try Data("\(version)\\n".utf8).write(
                to: URL(fileURLWithPath: arguments[2] + ".running-version"),
                options: .atomic
            )
            while true {
                Thread.sleep(forTimeInterval: 0.1)
            }
        } else {
            print("fixture")
        }
        """ + "\n"
        try Data(program.utf8).write(to: source, options: .withoutOverwriting)
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = ["swiftc", source.path, "-o", binary.path]
        try compile.run()
        compile.waitUntilExit()
        XCTAssertEqual(compile.terminationStatus, 0)
        return binary
    }

    private func storageHelperFixture(
        root: URL,
        version: String
    ) throws -> URL {
        try contractHelperFixture(
            root: root,
            name: "hostwright-storage-helper",
            version: version
        )
    }

    private func contractHelperFixture(
        root: URL,
        name: String,
        version: String
    ) throws -> URL {
        let source = root.appendingPathComponent(
            "\(name)-fixture.swift"
        )
        let binary = root.appendingPathComponent(
            name
        )
        if DistributionFileSystem.entryExists(binary) {
            return binary
        }
        let program = """
        import Foundation
        if Array(CommandLine.arguments.dropFirst()) == ["--version"] {
            print("\(version)")
        } else {
            FileHandle.standardError.write(
                Data("unsupported storage helper fixture command\\n".utf8)
            )
            exit(64)
        }
        """ + "\n"
        try Data(program.utf8).write(
            to: source,
            options: .withoutOverwriting
        )
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = ["swiftc", source.path, "-o", binary.path]
        try compile.run()
        compile.waitUntilExit()
        XCTAssertEqual(compile.terminationStatus, 0)
        return binary
    }

    private func writeUnsignedPackagePayload(
        at staging: URL, version: String, commit: String
    ) throws -> DistributionArtifactManifest {
        try DistributionFileSystem.createExclusiveDirectory(staging)
        let root = staging.deletingLastPathComponent()
        let binary = try compileLifecycleFixture(in: root.appendingPathComponent("fixture-\(staging.lastPathComponent)"), version: version)
        let helpers = [
            "bin/hostwright-network-helper": try contractHelperFixture(root: root, name: "hostwright-network-helper", version: "network-helper-protocol-v1"),
            "bin/hostwright-network-provider-worker": try contractHelperFixture(root: root, name: "hostwright-network-provider-worker", version: "network-provider-spi-v1"),
            "bin/hostwright-storage-helper": try storageHelperFixture(root: root, version: LocalStorageProviderContract.providerVersion)
        ]
        let files = try DistributionLayout.payloadModes.keys.sorted().map { path in
            let url = staging.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let mode = try XCTUnwrap(DistributionLayout.payloadModes[path])
            if DistributionLayout.shippedBinaryPaths.contains(path) {
                try DistributionFileSystem.copyRegularFile(from: helpers[path] ?? binary, to: url, mode: mode)
            } else {
                try DistributionFileSystem.writeNewFile(Data("Unsigned package test payload \(version): \(path)\n".utf8),
                                                       to: url, mode: mode)
            }
            return DistributionFileRecord(path: path, sha256: try DistributionHash.sha256(fileURL: url),
                                          sizeBytes: try DistributionFileSystem.size(of: url), mode: mode)
        }
        let manifest = DistributionArtifactManifest(artifactID: "hostwright-\(version)-macos-arm64-\(commit.prefix(12))",
            packageVersion: version, sourceCommit: commit, sourceDirty: true, architecture: "arm64",
            createdAt: DistributionTimestamp.string(Date()), files: files)
        try DistributionFileSystem.writeNewFile(try DistributionJSON.encode(manifest),
            to: staging.appendingPathComponent(DistributionLayout.manifestFileName), mode: 0o644)
        return manifest
    }

    private func makePackageStaging(
        artifact: VerifiedDistributionArtifact,
        at staging: URL
    ) throws {
        try FileManager.default.createDirectory(
            at: staging,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        for file in artifact.manifest.files {
            try DistributionFileSystem.copyRegularFile(
                from: artifact.extractedRoot.appendingPathComponent(file.path),
                to: staging.appendingPathComponent(file.path),
                mode: file.mode
            )
        }
        try DistributionFileSystem.writeNewFile(
            try DistributionJSON.encode(artifact.manifest),
            to: staging.appendingPathComponent(DistributionLayout.manifestFileName),
            mode: 0o644
        )
    }

    private func makePackageReceiptFixture(
        root: URL
    ) throws -> (controller: DistributionPackageReceiptController, marker: URL) {
        let marker = root.appendingPathComponent("package-receipt-version")
        let source = root.appendingPathComponent("package-receipt-fixture.swift")
        let executable = root.appendingPathComponent("package-receipt-fixture")
        let program = """
        import Foundation
        let arguments = Array(CommandLine.arguments.dropFirst())
        let marker = "\(marker.path)"
        switch arguments.first {
        case "--pkgs":
            if FileManager.default.fileExists(atPath: marker) {
                print("dev.hostwright.cli")
            }
        case "--pkg-info-plist":
            let version = try String(contentsOfFile: marker, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            print("<?xml version=\\\"1.0\\\" encoding=\\\"UTF-8\\\"?><plist version=\\\"1.0\\\"><dict><key>pkgid</key><string>dev.hostwright.cli</string><key>pkg-version</key><string>\\(version)</string><key>install-location</key><string></string><key>volume</key><string>/</string></dict></plist>")
        default:
            exit(64)
        }
        """ + "\n"
        try Data(program.utf8).write(to: source, options: .withoutOverwriting)
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = ["swiftc", source.path, "-o", executable.path]
        try compile.run()
        compile.waitUntilExit()
        XCTAssertEqual(compile.terminationStatus, 0)
        return (
            DistributionPackageReceiptController(
                executablePath: executable.path,
                stagingRoot: root.appendingPathComponent("unused-package-staging"),
                stagingOwnerUID: geteuid()
            ),
            marker
        )
    }

    private func writePackageCandidateManifest(
        _ manifest: DistributionArtifactManifest,
        name: String,
        root: URL
    ) throws -> URL {
        let url = root.appendingPathComponent("\(name)-manifest.json")
        try DistributionFileSystem.writeNewFile(
            try DistributionJSON.encode(manifest),
            to: url,
            mode: 0o644
        )
        return url
    }

    private func installLegacyPayload(
        artifact: VerifiedDistributionArtifact,
        prefix: URL
    ) throws {
        let legacyFiles = artifact.manifest.files.filter {
            DistributionLayout.legacyPayloadModesV1[$0.path] != nil
        }
        for file in legacyFiles {
            try DistributionFileSystem.copyRegularFile(
                from: artifact.extractedRoot.appendingPathComponent(file.path),
                to: prefix.appendingPathComponent(file.path),
                mode: file.mode
            )
        }
        let manifest = DistributionInstallManifest(
            schemaVersion: 1,
            artifactID: artifact.manifest.artifactID,
            sourceCommit: artifact.manifest.sourceCommit,
            packageVersion: artifact.manifest.packageVersion,
            files: legacyFiles,
            createdDirectories: []
        )
        try manifest.validate()
        let data = try DistributionJSON.encode(manifest)
        try DistributionFileSystem.writeNewFile(
            data,
            to: prefix.appendingPathComponent(DistributionLayout.installManifestFileName),
            mode: 0o644
        )
    }

    private func prepareFixtureState(lifecycle: DistributionInstalledLifecycle, prefix: URL) throws {
        let status = try XCTUnwrap(lifecycle.inspect(prefix: prefix).status)
        let path: String
        if let existing = status.stateDatabasePath { path = existing }
        else {
            let directory = prefix.deletingLastPathComponent().appendingPathComponent("prepared-state-" + prefix.lastPathComponent)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            path = directory.appendingPathComponent("state.sqlite").path
            try SQLiteStateStore(path: path).migrate()
        }
        _ = try lifecycle.prepareStateBinding(prefix: prefix,
            configuration: StateStoreConfiguration(explicitDatabasePath: path))
    }

    private func installWithPreparedState(
        lifecycle: DistributionInstalledLifecycle,
        artifact: VerifiedDistributionArtifact,
        prefix: URL,
        stateDatabasePath: String? = nil,
        requiredOperation: DistributionLifecycleOperation? = nil,
        cancellation: SecureSubprocessCancellation = SecureSubprocessCancellation()
    ) throws -> DistributionInstallationStatus {
        let inspection = try? lifecycle.inspect(prefix: prefix)
        let prior = inspection?.status
        var selectedPath = stateDatabasePath ?? prior?.stateDatabasePath
        let isUpgrade: Bool
        if let prior {
            if case .upgrade? = try? DistributionVersionTransition.classify(
                installedVersion: prior.installedManifest.packageVersion,
                installedCommit: prior.installedManifest.sourceCommit,
                candidateVersion: artifact.manifest.packageVersion,
                candidateCommit: artifact.manifest.sourceCommit
            ) { isUpgrade = true } else { isUpgrade = false }
        } else { isUpgrade = false }
        let needsPreparation = isUpgrade
        if needsPreparation, inspection?.readiness != .recoveryRequired {
            if selectedPath == nil {
                let stateDirectory = prefix.deletingLastPathComponent()
                    .appendingPathComponent("prepared-state-" + prefix.lastPathComponent)
                try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                selectedPath = stateDirectory.appendingPathComponent("state.sqlite").path
                try SQLiteStateStore(path: selectedPath!).migrate()
            }
            if let prior, let selectedPath, FileManager.default.fileExists(atPath: selectedPath) {
                if prior.stateDatabasePath == nil || prior.stateDatabasePath == selectedPath {
                    _ = try lifecycle.prepareStateBinding(prefix: prefix,
                        configuration: StateStoreConfiguration(explicitDatabasePath: selectedPath))
                }
            }
        }
        let status = try lifecycle.install(artifact: artifact, prefix: prefix,
            stateDatabasePath: selectedPath, requiredOperation: requiredOperation, cancellation: cancellation)
        if prior == nil, let selectedPath, FileManager.default.fileExists(atPath: selectedPath) {
            _ = try lifecycle.prepareStateBinding(prefix: prefix,
                configuration: StateStoreConfiguration(explicitDatabasePath: selectedPath))
        }
        return status
    }

    private func runInstalled(_ executable: URL, arguments: [String]) throws -> String {
        let result = try DistributionProcessRunner().run(
            executablePath: executable.path,
            arguments: arguments,
            label: "run installed lifecycle fixture",
            timeoutSeconds: 30
        )
        return result.standardOutput
    }

    private func fileDigest(_ url: URL) throws -> String {
        try DistributionHash.sha256(fileURL: url)
    }

    private func eventIDs(_ path: String) throws -> [String] {
        let connection = try SQLiteConnection(path: path, createIfNeeded: false, readOnly: true)
        defer { try? connection.close() }
        let values = try connection.query("SELECT id FROM event_ledger ORDER BY id")
            .compactMap { $0.first ?? nil }
        try connection.close()
        return values
    }

    private func regularFileContents(in directory: URL) throws -> [String: Data] {
        var contents: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() {
            let file = directory.appendingPathComponent(name)
            if try DistributionFileSystem.isRegularNonSymlink(file) {
                contents[name] = try Data(contentsOf: file)
            }
        }
        return contents
    }

    private func regularFileTreeContents(in directory: URL) throws -> [String: Data] {
        var contents: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted() {
            let file = directory.appendingPathComponent(path)
            if try DistributionFileSystem.isRegularNonSymlink(file) {
                contents[path] = try Data(contentsOf: file)
            }
        }
        return contents
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func withTemporaryRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostwright-dist-durable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
}
