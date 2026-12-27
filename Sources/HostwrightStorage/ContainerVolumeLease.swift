import CryptoKit
import Foundation
import HostwrightCore
import HostwrightRuntime

/// Hold the provider lock across VM configuration and activation. The helper
/// accepts only data directories belonging to an existing, attached volume.
package final class ContainerVolumeLease {
    package struct Binding: Codable, Equatable, Sendable {
        let volumeID: String
        let generation: Int
        let attachmentGeneration: Int
        let authoritySHA256: Data
        let device: UInt64
        let inode: UInt64
    }

    package let bindings: [Binding]
    private let session: LocalStorageFilesystemSession
    private let sources: [GuardedMountLease]

    package init(
        mounts: [RuntimeInventoryMount], context: RuntimeMutationContext,
        root: URL = LocalStorageProvider.defaultRootURL()
    ) throws {
        guard !mounts.isEmpty, mounts.count <= RuntimeInventoryLimits.maximumMountsPerContainer,
              Set(mounts.map(\.target)).count == mounts.count else {
            throw LocalStorageProviderError.invalidRequest
        }
        let provider = try LocalStorageFilesystemSession(rootURL: root, totalCapacityBytes: 1_099_511_627_776)
        session = provider
        var observed = [Binding]()
        sources = try mounts.map { mount in
            let directory = URL(fileURLWithPath: mount.source).deletingLastPathComponent()
            let id = directory.lastPathComponent
            let expected = root.appendingPathComponent("volumes").appendingPathComponent(id).appendingPathComponent("data")
            guard mount.kind == .volume, mount.source == expected.path,
                  mount.target.hasPrefix("/var/lib/"), mount.target.utf8.count <= 4096,
                  mount.target.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                      !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0")
                  }) else { throw LocalStorageProviderError.invalidRequest }
            let metadata = try provider.loadVolume(volumeID: id)
            let attachment = HostwrightResourceUUID.legacy(
                kind: "storage-attachment", identifier: "\(id):\(context.resourceUUID):\(mount.target)"
            )
            guard metadata.projectID == context.projectResourceUUID,
                  metadata.projectGeneration == context.projectGeneration,
                  id == HostwrightResourceUUID.legacy(
                    kind: "storage-volume", identifier: "\(metadata.projectID):\(metadata.name)"
                  ),
                  let current = metadata.attachments.first(where: {
                      $0.attachmentID == attachment && $0.consumerID == context.resourceUUID &&
                      $0.readOnly == (mount.access == .readOnly)
                  }) else { throw LocalStorageProviderError.ownershipMismatch }
            let lease = try GuardedMountSecurity.openBindSource(mount.source)
            // A new attachment can reuse the same ID, consumer, path and inode.
            let authority = "\(metadata.fencingToken):\(current.fencingToken)"
            observed.append(Binding(volumeID: id, generation: metadata.generation,
                                    attachmentGeneration: current.generation,
                                    authoritySHA256: Data(SHA256.hash(data: Data(authority.utf8))),
                                    device: lease.identity.device, inode: lease.identity.inode))
            return lease
        }
        bindings = observed
    }

    package func revalidate() throws {
        for source in sources { try GuardedMountSecurity.revalidate(source) }
    }
}
