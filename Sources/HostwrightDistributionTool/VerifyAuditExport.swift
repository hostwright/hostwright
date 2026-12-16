import Darwin
import Foundation
import HostwrightControlPlane
import HostwrightDistribution
import HostwrightState

func verifyAuditExport(_ input: URL) throws -> AuditVerificationReport {
    let maximumBytes = AuditExportLimits.maximumBytes
    let descriptor = open(input.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
        throw DistributionError.invalidArtifact("audit export must be a readable regular file")
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
          metadata.st_size > 0, metadata.st_size <= maximumBytes else {
        throw DistributionError.invalidArtifact("audit export must be a nonempty regular file of at most 32 MiB")
    }
    do {
        guard let bytes = try handle.read(upToCount: maximumBytes + 1),
              bytes.count == metadata.st_size else {
            throw DistributionError.invalidArtifact("audit export changed or could not be read")
        }
        return try TamperEvidentAuditTrail.verifyExport(bytes)
    } catch {
        throw DistributionError.invalidArtifact("audit export signed-chain verification failed")
    }
}
