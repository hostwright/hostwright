import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightObservability
import HostwrightPolicy
import Synchronization
import XCTest
@testable import HostwrightDaemon
@testable import HostwrightState

final class DaemonClusterRemoteEventsTests: XCTestCase {
    func testCancelledRemoteEventReadRecordsThePreparedAttemptWithoutAdvancingCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let spool = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try spool.migrate()
        let fixture = try MeasuredWorkerLink(controlStore: control)
        let authority = fixture.authority
        try spool.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO cluster_membership (
                    singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation, membership_epoch
                ) VALUES (1, ?, ?, ?, ?, 1, 1)
                """, bindings: [authority.clusterUUID, fixture.workerID, authority.controlNodeUUID].map { .text($0.uuidString.lowercased()) }
                    + [.text(authority.authoritySHA256)])
        }
        let controlAudit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: spool, keyStore: InMemoryAuditSigningKeyStore())
        try spool.events.appendClusterEvent(.assignmentAccepted, operation: ClusterOperationContext(), nodeUUID: fixture.workerID)
        let prepared = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { prepared.continuation.finish(); release.continuation.finish() }

        try await fixture.withSession(workerStore: spool, collectEvents: { query, _, operation in
            let reply = try DaemonClusterRemoteEvents.workerPage(query, store: spool, operationUUID: operation)
            try DaemonClusterRemoteEvents.recordPageExchange(reply, query: query, operation: operation,
                control: authority.controlNodeUUID, side: .worker, recorder: workerAudit)
            prepared.continuation.yield(())
            var barrier = release.stream.makeAsyncIterator()
            _ = await barrier.next()
            return reply
        }) { session, timeout in
            defer { release.continuation.finish() }
            let links = DaemonClusterControlLinks()
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: fixture.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: .init(store: control))
            let collector = DaemonClusterRemoteEvents(store: control, links: links, auditRecorder: controlAudit)
            let collecting = Task { try await collector.collect(link) }
            defer { collecting.cancel() }
            try await withQUICTimeout(timeout) {
                var barrier = prepared.stream.makeAsyncIterator()
                let signal = await barrier.next()
                _ = try XCTUnwrap(signal)
            }
            collecting.cancel()
            do {
                try await collecting.value
                XCTFail("Expected cancellation before the prepared page reached control.")
            } catch {
                XCTAssertTrue(error is CancellationError, "Unexpected collection result: \(type(of: error))")
            }

            let prepared = try XCTUnwrap(JSONDecoder().decode(AuditExportBundle.self, from: workerAudit.exportVerified())
                .records.map(\.record).first { $0.reasonCode == "cluster.link.event-page.prepared" })
            let audit = try JSONDecoder().decode(AuditExportBundle.self, from: controlAudit.exportVerified()).records.map(\.record)
            XCTAssertEqual(audit.map(\.reasonCode), ["cluster.link.event-read.unconfirmed"])
            let attempt = try XCTUnwrap(audit.first)
            XCTAssertEqual(attempt.operationRef, prepared.operationRef)
            XCTAssertEqual(attempt.requestID, prepared.requestID)
            XCTAssertEqual(attempt.payloadDigest, prepared.payloadDigest)
            XCTAssertTrue(try ClusterRemoteEventRepository(store: control).retainedPage(node: fixture.workerID,
                after: nil, pageSize: 4).events.isEmpty)
        }
    }

    func testResumesThroughTheEnrolledLinkAndRejectsTheRetiredLinksReply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let control = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        let spool = SQLiteStateStore(path: root.appendingPathComponent("worker.sqlite").path)
        try control.migrate()
        try spool.migrate()
        let worker = try MeasuredWorkerLink(controlStore: control)
        let authority = worker.authority
        try spool.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO cluster_membership (
                    singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation, membership_epoch
                ) VALUES (1, ?, ?, ?, ?, 1, 1)
                """, bindings: [authority.clusterUUID, worker.workerID, authority.controlNodeUUID].map { .text($0.uuidString.lowercased()) }
                    + [.text(authority.authoritySHA256)])
        }

        let links = DaemonClusterControlLinks()
        let repository = ClusterWorkerRemovalRepository(store: control)
        let controlAudit = TamperEvidentAuditTrail(store: control, keyStore: InMemoryAuditSigningKeyStore())
        let workerAudit = TamperEvidentAuditTrail(store: spool, keyStore: InMemoryAuditSigningKeyStore())
        let collector = DaemonClusterRemoteEvents(store: control, links: links, auditRecorder: controlAudit)
        let persisted = ClusterRemoteEventRepository(store: control)
        let operation = ClusterOperationContext()
        let rolloutPermit = UUID()
        let singleEventPages = Mutex(false)
        let dropPreparedReply = Mutex(true)
        try spool.events.appendClusterEvent(.assignmentAccepted, operation: operation, nodeUUID: worker.workerID)

        @Sendable func collect(_ query: ClusterWorkerEventsQuery, _ handoff: ClusterSessionHandoff, _ operationUUID: UUID) throws -> ClusterWorkerEventsReply {
            XCTAssertEqual(query.targetNodeUUID, worker.workerID)
            XCTAssertEqual(handoff.nodeID, ClusterNodeID(uuid: authority.controlNodeUUID))
            if singleEventPages.withLock({ $0 }) {
                return .page(try ClusterRemoteEventPage.readWorker(store: spool, node: worker.workerID, after: query.after, pageSize: 1))
            }
            let reply = try DaemonClusterRemoteEvents.workerPage(query, store: spool, operationUUID: operationUUID)
            try DaemonClusterRemoteEvents.recordPageExchange(reply, query: query, operation: operationUUID,
                control: authority.controlNodeUUID, side: .worker, recorder: workerAudit)
            if dropPreparedReply.withLock({ pending in
                let drop = pending
                pending = false
                return drop
            }) {
                throw ClusterQUICLinkError.closed
            }
            return reply
        }
        func register(_ session: ClusterEnrolledHeartbeat.ControlSession) throws -> DaemonClusterControlLinks.Link {
            let link = DaemonClusterControlLinks.Link(target: .init(nodeUUID: worker.workerID, address: "127.0.0.1:4431",
                serverSHA256: session.worker.certificateSHA256), authority: authority, session: session)
            try links.register(link, repository: repository)
            return link
        }
        try await worker.withSession(workerStore: spool, collectEvents: collect) { first, _ in
            let retired = try register(first)
            do {
                try await collector.collect(retired)
                XCTFail("The worker prepared a page but its reply was lost.")
            } catch {
                XCTAssertTrue(try persisted.retainedPage(node: worker.workerID, after: nil, pageSize: 4).events.isEmpty)
            }
            let lostWorkerExport = try workerAudit.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(lostWorkerExport).health, .healthy)
            let prepared = try XCTUnwrap(JSONDecoder().decode(AuditExportBundle.self, from: lostWorkerExport)
                .records.map(\.record).first { $0.reasonCode == "cluster.link.event-page.prepared" })
            let lostControlExport = try controlAudit.exportVerified()
            XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(lostControlExport).health, .healthy)
            let lost = try JSONDecoder().decode(AuditExportBundle.self, from: lostControlExport)
                .records.map(\.record).filter { $0.reasonCode.hasPrefix("cluster.link.event-read.") }
            XCTAssertEqual(lost.map(\.outcome), ["unconfirmed"])
            let attempt = try XCTUnwrap(lost.first)
            XCTAssertEqual(attempt.operationRef, prepared.operationRef)
            XCTAssertEqual(attempt.requestID, prepared.requestID)
            XCTAssertEqual(attempt.target, prepared.target)
            XCTAssertEqual(attempt.payloadDigest, prepared.payloadDigest)
            try await collector.collect(retired)
            let firstPage = try persisted.retainedPage(node: worker.workerID, after: nil, pageSize: 4)
            XCTAssertEqual(firstPage.events.map(\.event.type), [ClusterEventKind.assignmentAccepted.rawValue])
            let cursor = try XCTUnwrap(firstPage.nextCursor)
            let retainedID = try XCTUnwrap(firstPage.events.first?.event.id)
            try spool.withValidatedConnection {
                try $0.run("DELETE FROM event_ledger WHERE id = ?", bindings: [.text(retainedID)])
            }
            try spool.events.appendClusterEvent(.assignmentCompleted, operation: operation, nodeUUID: worker.workerID)
            try spool.events.append([EventLedger.clusterRecord(.assignmentReplicaReplaced, operation: operation,
                nodeUUID: worker.workerID, rolloutPermitUUID: rolloutPermit)])
            let delayedQuery = ClusterWorkerEventsQuery(targetNodeUUID: worker.workerID, after: cursor)
            let delayed = try await first.collectEvents(delayedQuery, timeout: .seconds(2))
            func verifiedControlRecords() throws -> [AuditRecord] {
                let export = try controlAudit.exportVerified()
                return try JSONDecoder().decode(AuditExportBundle.self, from: export).records.map(\.record)
            }
            do {
                try await collector.importPage(delayed, query: delayedQuery, from: retired, deadline: .now - .seconds(1))
                XCTFail("An event page must not be imported after its deadline.")
            } catch let error as ClusterQUICLinkError {
                XCTAssertEqual(error, .timedOut)
            }
            XCTAssertEqual(try persisted.cursor(node: worker.workerID, authority: authority,
                                                serverSHA256: first.worker.certificateSHA256), cursor)
            let rejectedImport = try XCTUnwrap(verifiedControlRecords().first {
                $0.requestID == delayedQuery.requestUUID.uuidString.lowercased()
            })
            let preparedImport = try XCTUnwrap(JSONDecoder().decode(AuditExportBundle.self, from: workerAudit.exportVerified())
                .records.map(\.record).first { $0.requestID == rejectedImport.requestID })
            XCTAssertEqual(rejectedImport.outcome, "unconfirmed")
            XCTAssertEqual(rejectedImport.operationRef, preparedImport.operationRef)
            XCTAssertEqual(rejectedImport.target, preparedImport.target)
            XCTAssertEqual(rejectedImport.payloadDigest, preparedImport.payloadDigest)

            let beforeLeafChange = try verifiedControlRecords()
            func setEnrolledLeaf(_ fingerprint: String) throws {
                try control.withValidatedConnection {
                    try $0.run("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE node_uuid = ?",
                               bindings: [.text(fingerprint), .text(worker.workerID.uuidString.lowercased())])
                }
            }
            try setEnrolledLeaf(String(repeating: "9", count: 64))
            XCTAssertTrue(links.areCurrent([retired]))
            XCTAssertThrowsError(try collector.accept(delayed, after: cursor, from: retired,
                deadline: ContinuousClock.now + .seconds(1), query: delayedQuery)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
            }
            XCTAssertEqual(try verifiedControlRecords(), beforeLeafChange)
            try setEnrolledLeaf(first.worker.certificateSHA256)
            first.fence()
            XCTAssertEqual(links.link(for: worker.workerID)?.id, retired.id)
            XCTAssertThrowsError(try collector.accept(delayed, after: cursor, from: retired,
                                                       deadline: ContinuousClock.now + .seconds(1))) {
                XCTAssertEqual($0 as? ClusterRemoteEventError, .unauthorizedNode)
            }
            XCTAssertEqual(try persisted.retainedPage(node: worker.workerID, after: nil, pageSize: 4), firstPage)
            try await worker.withSession(workerStore: spool, collectEvents: collect) { second, _ in
                let current = try register(second)
                let reopened = SQLiteStateStore(configuration: control.configuration)
                let resumed = DaemonClusterRemoteEvents(store: reopened, links: links, auditRecorder: controlAudit)
                XCTAssertThrowsError(try resumed.accept(delayed, after: cursor, from: retired,
                                                        deadline: ContinuousClock.now + .seconds(1))) {
                    XCTAssertEqual($0 as? ClusterRemoteEventError, .unauthorizedNode)
                }
                XCTAssertEqual(try persisted.retainedPage(node: worker.workerID, after: nil, pageSize: 4), firstPage)
                try await resumed.collect(current)
                let beforeEmptyPoll = try verifiedControlRecords()
                try await resumed.collect(current)
                XCTAssertEqual(try verifiedControlRecords(), beforeEmptyPoll)
                let page = try ClusterRemoteEventRepository(store: reopened).retainedPage(node: worker.workerID, after: cursor, pageSize: 4)
                let expectedTypes = [ClusterEventKind.assignmentCompleted.rawValue, ClusterEventKind.assignmentReplicaReplaced.rawValue]
                XCTAssertEqual(page.events.map(\.event.type), expectedTypes)
                XCTAssertEqual(page.events.compactMap(\.clusterOperationUUID), Array(repeating: operation.clusterOperationUUID, count: 2))
                XCTAssertEqual(page.events.compactMap { ClusterEventPayload.decode($0.event)?.rolloutPermitUUID }, [rolloutPermit])
                XCTAssertNotEqual(page.nextCursor, cursor)
                let gapEvents = try reopened.events.loadAll().filter { $0.type == ClusterEventKind.eventRetentionGap.rawValue }
                XCTAssertEqual(gapEvents.compactMap { ClusterEventPayload.decode($0)?.clusterOperationUUID },
                               [current.session.clusterOperationUUID])
                let workerGaps = try spool.events.loadAll().filter { $0.type == ClusterEventKind.eventRetentionGap.rawValue }
                XCTAssertEqual(workerGaps.compactMap { ClusterEventPayload.decode($0)?.clusterOperationUUID },
                               [retired.session.clusterOperationUUID, current.session.clusterOperationUUID])
                func eventReads(_ trail: TamperEvidentAuditTrail) throws -> [AuditRecord] {
                    let bytes = try trail.exportVerified()
                    XCTAssertEqual(try TamperEvidentAuditTrail.verifyExport(bytes).health, .healthy)
                    return try JSONDecoder().decode(AuditExportBundle.self, from: bytes).records.map(\.record)
                        .filter { $0.reasonCode.hasPrefix("cluster.link.event-") }
                }
                let publishedReads = try eventReads(controlAudit).filter { $0.outcome == "received" }
                let preparedReads = try eventReads(workerAudit)
                XCTAssertEqual(publishedReads.map(\.reasonCode), [
                    "cluster.link.event-page.received", "cluster.link.event-retention-gap.received",
                ])
                XCTAssertEqual(preparedReads.map(\.reasonCode), [
                    "cluster.link.event-page.prepared", "cluster.link.event-page.prepared",
                    "cluster.link.event-retention-gap.prepared", "cluster.link.event-retention-gap.prepared",
                ])
                let firstPrepared = try XCTUnwrap(preparedReads.dropFirst().first)
                let resumedPrepared = try XCTUnwrap(preparedReads.last)
                for (received, prepared) in zip(publishedReads, [firstPrepared, resumedPrepared]) {
                    XCTAssertEqual(received.operationRef, prepared.operationRef)
                    XCTAssertEqual(received.requestID, prepared.requestID)
                    XCTAssertEqual(received.target, prepared.target)
                    XCTAssertEqual(received.payloadDigest, prepared.payloadDigest)
                }
                XCTAssertEqual(publishedReads.last?.operationRef, current.session.clusterOperationUUID.uuidString.lowercased())
                let discarded = try XCTUnwrap(preparedReads.dropFirst(2).first)
                XCTAssertFalse(publishedReads.contains { $0.requestID == discarded.requestID })

                let stamp = ISO8601DateFormatter().string(from: Date())
                let hash = String(repeating: "a", count: 40)
                try control.controlIdentities.bootstrap(.init(subjectID: "owner", userID: 501,
                    codeIdentity: .init(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-events-fixture",
                                        codeDirectoryHash: hash, validationMode: .installedRequirement),
                    declaredBySubjectID: "owner", declaredAt: stamp, updatedAt: stamp))
                try control.rbac.bootstrapDefaultRolesAndOwner(subjectID: "owner", timestamp: stamp)
                let subject = LocalSubject(identifier: "owner", userID: 501, codeIdentityHash: hash)
                let rbac = RBACAuthorizationEngine(repository: control.rbac)
                let authorization = DaemonClusterInitialUpAuthorization(store: control, rbac: rbac, admission: AdmissionPolicyEngine(repository: control.admission))
                let route = try CLIControlRoute.classify(arguments: ["cluster", "events", "--node", worker.workerID.uuidString,
                                                                      "--cursor", cursor, "--json"])
                XCTAssertEqual(route.authorizationScope.resourceIdentifier, worker.workerID.uuidString.lowercased())
                XCTAssertFalse(route.mutating)
                let request = ControlRequestEnvelope(protocolRevision: .current, requestID: UUID().uuidString.lowercased(),
                    operation: route.operation, timeoutMilliseconds: 5_000, body: route.requestBody())
                var environment = CLIEnvironment.live.authorizingClusterLifecycle(as: "owner", caller: .init(request: request, actor: subject))
                environment.clusterWorkerEvents = { options, caller in
                    try authorization.workerEventsFence(options, caller: caller)()
                    return try persisted.retainedPage(node: options.node, after: options.cursor, pageSize: options.limit)
                }
                let prepared = try XCTUnwrap(CLIControlCommandExecutor.prepare(request: request, environment: environment))
                XCTAssertEqual(try rbac.authorize(subject: subject, request: prepared.request, at: Date()).effect, .allow)
                let result = try CLIControlResultContract.result(from: CLIControlCommandExecutor.execute(prepared: prepared))
                XCTAssertEqual(result.exitCode, 0, result.standardError)
                let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
                let events = try XCTUnwrap(output["events"] as? [[String: Any]])
                XCTAssertEqual(events.compactMap { $0["type"] as? String }, expectedTypes)
                let payload = try XCTUnwrap(events.last?["payloadJSONRedacted"] as? String)
                XCTAssertEqual(ClusterEventPayload.decode(payload)?.rolloutPermitUUID, rolloutPermit)
                XCTAssertEqual(output["nextCursor"] as? String, page.nextCursor)

                let next = try EventLedger.clusterRecord(.assignmentAccepted, operation: operation, nodeUUID: worker.workerID)
                try spool.events.append([next])
                func writePayload(_ payload: String) throws {
                    try spool.withValidatedConnection {
                        try $0.run("UPDATE event_ledger SET payload_json_redacted = ? WHERE id = ?",
                                   bindings: [.text(payload), .text(next.id)])
                    }
                }
                func requireIntegrityRefusal() async throws {
                    do {
                        try await resumed.collect(current)
                        XCTFail("A malformed worker record must stop replication.")
                    } catch {
                        XCTAssertEqual(error as? ClusterRemoteEventError, .eventDigestMismatch)
                    }
                    XCTAssertEqual(try persisted.retainedPage(node: worker.workerID, after: cursor, pageSize: 4), page)
                }
                try spool.withValidatedConnection {
                    try $0.run("UPDATE event_ledger SET severity = 'invalid' WHERE id = ?", bindings: [.text(next.id)])
                }
                try await requireIntegrityRefusal()
                try spool.withValidatedConnection {
                    try $0.run("UPDATE event_ledger SET severity = ?, id = 'invalid event id' WHERE id = ?",
                               bindings: [.text(next.severity.rawValue), .text(next.id)])
                }
                try await requireIntegrityRefusal()
                try spool.withValidatedConnection {
                    try $0.run("UPDATE event_ledger SET id = ? WHERE id = 'invalid event id'", bindings: [.text(next.id)])
                }
                try writePayload("not-json")
                try await requireIntegrityRefusal()
                try await requireIntegrityRefusal()
                let notices = try reopened.events.loadAll().filter { $0.type == ClusterEventKind.eventIntegrityMismatch.rawValue }
                XCTAssertEqual(notices.compactMap { ClusterEventPayload.decode($0)?.nodeUUID }, [worker.workerID])
                let workerNotices = try spool.events.loadAll().filter { $0.type == ClusterEventKind.eventIntegrityMismatch.rawValue }
                XCTAssertEqual(try XCTUnwrap(notices.first).payloadJSONRedacted, try XCTUnwrap(workerNotices.first).payloadJSONRedacted)
                XCTAssertEqual(workerNotices.count, 1)
                let controlRefusals = try eventReads(controlAudit).filter { $0.reasonCode == "cluster.link.event-integrity-mismatch.received" }
                let workerRefusals = try eventReads(workerAudit).filter { $0.reasonCode == "cluster.link.event-integrity-mismatch.prepared" }
                XCTAssertEqual(controlRefusals.count, 4)
                XCTAssertEqual(controlRefusals.map(\.requestID), workerRefusals.map(\.requestID))
                XCTAssertEqual(controlRefusals.map(\.payloadDigest), workerRefusals.map(\.payloadDigest))
                try writePayload(next.payloadJSONRedacted)
                try await resumed.collect(current)
                let recovered = try persisted.retainedPage(node: worker.workerID, after: page.nextCursor, pageSize: 4)
                XCTAssertEqual(recovered.events.map(\.event.id), [next.id])

                let backlog = try (0..<5).map { _ in
                    try EventLedger.clusterRecord(.assignmentCompleted, operation: operation, nodeUUID: worker.workerID)
                }
                try spool.events.append(backlog)
                singleEventPages.withLock { $0 = true }
                try await resumed.collect(current)
                let firstBatch = try persisted.retainedPage(node: worker.workerID, after: recovered.nextCursor, pageSize: 8)
                XCTAssertEqual(firstBatch.events.map(\.event.id), Array(backlog.prefix(4)).map(\.id))
                try await resumed.collect(current)
                let complete = try persisted.retainedPage(node: worker.workerID, after: recovered.nextCursor, pageSize: 8)
                XCTAssertEqual(complete.events.map(\.event.id), backlog.map(\.id))

                try spool.events.appendClusterEvent(.assignmentAccepted, operation: operation, nodeUUID: worker.workerID)
                let fencedAudit = ClusterReadAuditHook(trail: controlAudit) { event in
                    guard event.reasonCode == "cluster.link.event-page.received" else { return }
                    let acquired = DispatchSemaphore(value: 0)
                    DispatchQueue.global().async {
                        _ = links.snapshot()
                        acquired.signal()
                    }
                    XCTAssertEqual(acquired.wait(timeout: .now() + 1), .success,
                                   "Audit persistence must not hold the control link registry lock")
                    current.session.fence()
                }
                let fenced = DaemonClusterRemoteEvents(store: reopened, links: links, auditRecorder: fencedAudit)
                do {
                    try await fenced.collect(current)
                    XCTFail("Event intake must recheck the session after the received audit")
                } catch {
                    XCTAssertEqual(error as? ClusterEnrolledLinkError, .unauthorizedPeer)
                }
                let afterFence = try persisted.retainedPage(node: worker.workerID, after: recovered.nextCursor, pageSize: 8)
                XCTAssertEqual(afterFence, complete)
            }
        }
    }
}
