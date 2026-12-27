import Containerization
import Foundation
import HostwrightCore
import HostwrightRuntime
@testable import HostwrightContainerizationHelper
@testable import HostwrightStorage
import XCTest

final class ContainerizationVolumeRecoveryTests: XCTestCase {
    func testReopenChecksStoredVolumeBeforeSDKConfiguration() throws {
        for readOnly in [true, false] {
            let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".volume-reopen-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let storage = root.appendingPathComponent("provider")
            let state = root.appendingPathComponent("helper")
            let project = UUID().uuidString.lowercased()
            let resource = UUID().uuidString.lowercased()
            let token = UUID().uuidString.lowercased()
            let volume = HostwrightResourceUUID.legacy(kind: "storage-volume", identifier: "\(project):items")
            let target = "/var/lib/queue"
            let source = storage.appendingPathComponent("volumes/\(volume)/data").path
            let attachment = HostwrightResourceUUID.legacy(kind: "storage-attachment", identifier: "\(volume):\(resource):\(target)")
            let context = RuntimeMutationContext(providerID: .appleContainerization, capabilitySHA256: String(repeating: "a", count: 64),
                operationID: "create-queue", resourceUUID: resource, resourceGeneration: 1,
                projectResourceUUID: project, projectGeneration: 1, providerGeneration: 1, fencingToken: token)
            let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "queue")
            let mount = RuntimeInventoryMount(source: source, target: target, kind: .volume, access: readOnly ? .readOnly : .readWrite)
            let request = ContainerizationHelperCreatePayload(
                resourceIdentifier: RuntimeManagedResourceIdentity.resourceIdentifier(for: identity),
                resourceUUID: resource, projectUUID: project, logicalServiceName: identity.serviceName,
                image: .init(reference: "example.local/demo@sha256:" + String(repeating: "c", count: 64),
                             descriptorDigest: "sha256:" + String(repeating: "c", count: 64),
                             variantDigest: "sha256:" + String(repeating: "d", count: 64), architecture: "arm64", operatingSystem: "linux"),
                command: ["/bin/sleep", "30"], environment: [],
                labels: try RuntimeManagedResourceIdentity.labels(for: identity, context: context)
                    .map { .init(key: $0.key, value: $0.value) },
                volumeMounts: [mount], cpuCount: 1, memoryBytes: 268_435_456)
            do {
                let provider = try LocalStorageFilesystemSession(rootURL: storage, totalCapacityBytes: 1_099_511_627_776)
                _ = try provider.createVolume(.init(volumeID: volume, name: "items", projectID: project, projectGeneration: 1,
                    generation: 1, fencingToken: token, capacityBytes: 16_777_216, retention: .retain, attachments: [
                        .init(attachmentID: attachment, consumerID: resource, generation: 1, fencingToken: token, readOnly: readOnly)
                    ]))
            }
            do {
                let store = try ContainerizationHelperStateStore(rootURL: state)
                var record = ContainerizationHelperPersistedRecord(request: request, context: context)
                record.phase = .stopped
                XCTAssertThrowsError(try store.save(record))
                try record.bindVolumes(root: storage)
                try store.save(record)
            }
            let reopened = try ContainerizationHelperStateStore(rootURL: state)
            let record = try XCTUnwrap(reopened.loadRecords().first)
            XCTAssertEqual(record.volumeMounts, [mount])
            do {
                let lease = try XCTUnwrap(record.volumeLease(root: storage))
                var configuration = LinuxContainer.Configuration()
                record.configure(&configuration, resources: .init(),
                                 writer: try reopened.logWriter(resourceIdentifier: record.resourceIdentifier), guestPolicyShare: nil)
                try lease.revalidate()
                let share = try XCTUnwrap(configuration.mounts.first { $0.destination == target })
                XCTAssertEqual(share.source, source)
                XCTAssertEqual(share.type, "virtiofs")
                XCTAssertEqual(share.options.contains("ro"), readOnly)
                XCTAssertTrue(share.options.contains("nodev") && share.options.contains("nosuid"))
            }
            // A detach and reattach can leave the provider directory and consumer unchanged.
            func replaceAuthority(volumeFence: String, attachmentFence: String, generation: Int) throws {
                let provider = try LocalStorageFilesystemSession(rootURL: storage, totalCapacityBytes: 1_099_511_627_776)
                try provider.writeVolume(.init(volumeID: volume, name: "items", projectID: project, projectGeneration: 1,
                    generation: 1, fencingToken: volumeFence, capacityBytes: 16_777_216, retention: .retain, attachments: [
                        .init(attachmentID: attachment, consumerID: resource, generation: generation,
                              fencingToken: attachmentFence, readOnly: readOnly)
                    ]))
            }
            let other = UUID().uuidString.lowercased()
            for (volumeFence, attachmentFence, generation) in [(token, other, 1), (token, token, 2), (other, token, 1)] {
                try replaceAuthority(volumeFence: volumeFence, attachmentFence: attachmentFence, generation: generation)
                XCTAssertThrowsError(try record.volumeLease(root: storage)) { error in
                    guard case ContainerizationHelperBackendError.conflict = error else { return XCTFail("Unexpected error: \(error)") }
                }
            }
            try replaceAuthority(volumeFence: token, attachmentFence: token, generation: 1)
            XCTAssertNotNil(try record.volumeLease(root: storage))
            try FileManager.default.moveItem(atPath: source, toPath: source + ".original")
            try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            XCTAssertThrowsError(try record.volumeLease(root: storage)) { error in
                guard case ContainerizationHelperBackendError.conflict = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }
}
