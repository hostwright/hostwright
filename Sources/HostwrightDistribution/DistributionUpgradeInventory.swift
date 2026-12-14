import Darwin
import Foundation

/// Only installed generations and their rollback transactions may use the
/// historical inventory. Candidate artifacts must still satisfy today's pins.
enum DistributionUpgradeInventory {
    static let publishedCommit = "9df19732120d8220ed76a05a234177c483d42dff"
    static let blobRoot = "share/hostwright/containerization/vminit/blobs/sha256/"
    static let publishedBlobs: [String: DistributionFileRecord] = {
        let sizes = [
            "2dfd62ec0dadc8639b0d9791290c7f7cbb5bf6c6c8be835a206146f8783b2de0": 67_299_790,
            "3a5094a64cdef4cf046d2c14c4ddcc7b90b9cb3770557448057963f3bf407ee6": 406,
            "3fb2ac47d7b42b5021eeb8df651ef59376d21a195ead7e6c06d165b033b01542": 151
        ]
        return Dictionary(uniqueKeysWithValues: sizes.map { digest, size in
            let path = blobRoot + digest
            return (path, DistributionFileRecord(path: path, sha256: digest, sizeBytes: size, mode: 0o644))
        })
    }()

    static func installedModes(for manifest: DistributionInstallManifest) throws -> [String: Int] {
        guard manifest.sourceCommit == publishedCommit, manifest.packageVersion == "0.0.2" else {
            return DistributionLayout.payloadModes
        }
        var modes = DistributionLayout.payloadModes.filter { !$0.key.hasPrefix(blobRoot) }
        for (path, blob) in publishedBlobs {
            guard manifest.files.contains(blob) else { throw DistributionError.installOwnershipMismatch(path) }
            modes[path] = blob.mode
        }
        return modes
    }

    static func checkNewPaths(from old: DistributionInstallManifest?, to new: DistributionInstallManifest, prefix: URL) throws {
        let owned = Set(old?.files.map(\.path) ?? [])
        for file in new.files where !owned.contains(file.path) {
            guard !DistributionFileSystem.entryExists(prefix.appendingPathComponent(file.path)) else {
                throw DistributionError.installOwnershipMismatch(file.path)
            }
        }
    }

    static let transactionFiles = Set(
        [
            DistributionLayout.lifecycleRollbackFileName, DistributionLayout.lifecycleBackupInventoryFileName,
            "state/state.sqlite", "owner-session-v1.json", "owner-helper/bin/hostwright-dist"
        ] + ["staged", "backup"].flatMap { root in
            (Array(DistributionLayout.payloadModes.keys) + [DistributionLayout.installManifestFileName]).map {
                "\(root)/\($0)"
            }
        }
    )

    static func historicalBlob(for entry: String) -> DistributionFileRecord? {
        let parts = entry.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, parts[0] == "staged" || parts[0] == "backup" else { return nil }
        return publishedBlobs[String(parts[1])]
    }
}
