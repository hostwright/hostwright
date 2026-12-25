import Foundation
import HostwrightCore
import HostwrightRuntime
@testable import HostwrightStorage
import XCTest

final class ContainerVolumeLeaseTests: XCTestCase {
    func testOnlyAttachedManagedDirectoryIsAvailableUntilActivationCompletes() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".volume-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let project = UUID().uuidString.lowercased()
        let token = UUID().uuidString.lowercased()
        let volume = HostwrightResourceUUID.legacy(kind: "storage-volume", identifier: "\(project):data")
        let target = "/var/lib/workload"
        let attachment = HostwrightResourceUUID.legacy(kind: "storage-attachment", identifier: "\(volume):\(id):\(target)")
        let source = root.appendingPathComponent("volumes/\(volume)/data").path
        func context(_ generation: Int = 1, workload: String? = nil, owner: String? = nil) -> RuntimeMutationContext {
            .init(providerID: .appleContainerization, capabilitySHA256: String(repeating: "a", count: 64),
                  operationID: id, resourceUUID: workload ?? id, resourceGeneration: 1, projectResourceUUID: owner ?? project,
                  projectGeneration: generation, providerGeneration: 1, fencingToken: token)
        }
        func mount(_ path: String, _ destination: String, _ access: RuntimeInventoryMountAccess = .readWrite) -> RuntimeInventoryMount {
            .init(source: path, target: destination, kind: .volume, access: access)
        }
        func persist(attached: Bool) throws {
            let fs = try LocalStorageFilesystemSession(rootURL: root, totalCapacityBytes: 1_099_511_627_776)
            let metadata = LocalStorageVolumeMetadata(volumeID: volume, name: "data", projectID: project, projectGeneration: 1,
                generation: 1, fencingToken: token, capacityBytes: 16_777_216, retention: .retain, attachments: attached
                    ? [.init(attachmentID: attachment, consumerID: id, generation: 1, fencingToken: token, readOnly: false)] : [])
            if attached { _ = try fs.createVolume(metadata) } else { try fs.writeVolume(metadata) }
        }
        try persist(attached: true)
        let mounts = [mount(source, target)]
        for denied in [mount(source, "/var/lib/other"), mount(source, target, .readOnly), mount(root.path, target),
                       mount(source, "/var/lib/../etc"), mount(source, "/"), mount(source + "/", target)] {
            XCTAssertThrowsError(try ContainerVolumeLease(mounts: [denied], context: context(), root: root))
        }
        XCTAssertThrowsError(try ContainerVolumeLease(mounts: mounts + mounts, context: context(), root: root))
        XCTAssertThrowsError(try ContainerVolumeLease(mounts: mounts, context: context(2), root: root))
        let other = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try ContainerVolumeLease(mounts: mounts, context: context(workload: other), root: root))
        XCTAssertThrowsError(try ContainerVolumeLease(mounts: mounts, context: context(owner: other), root: root))
        let bindings: [ContainerVolumeLease.Binding]
        do {
            let lease = try ContainerVolumeLease(mounts: mounts, context: context(), root: root)
            bindings = lease.bindings
            try lease.revalidate()
            XCTAssertThrowsError(try persist(attached: false))
            try FileManager.default.moveItem(atPath: source, toPath: source + ".previous")
            try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            XCTAssertThrowsError(try lease.revalidate())
        }
        XCTAssertNotEqual(try ContainerVolumeLease(mounts: mounts, context: context(), root: root).bindings, bindings)
        try persist(attached: false)
        XCTAssertThrowsError(try ContainerVolumeLease(mounts: mounts, context: context(), root: root))
    }
}
