import Darwin
import Foundation
import HostwrightCore

func isCanonicalLifecycleUUID(_ value: String) -> Bool {
    guard let identifier = UUID(uuidString: value) else { return false }
    return identifier.uuidString.lowercased() == value
}

struct DaemonLifecycleOwnershipRecord: Codable, Equatable {
    let schemaVersion: Int
    let kind: String
    let installationID: String
    let generation: Int
    let label: String
    let domain: String
    let propertyListPath: String
    let propertyListSHA256: String
    let daemonExecutablePath: String
    let configPath: String
    let workerListener: DaemonWorkerListenerConfiguration?
    let desiredLoaded: Bool
    let disabled: Bool
    let updatedAt: String

    init(
        installationID: String,
        generation: Int,
        layout: DaemonLifecycleLayout,
        propertyListSHA256: String,
        daemonExecutablePath: String,
        configPath: String,
        desiredLoaded: Bool,
        disabled: Bool,
        updatedAt: String,
        workerListener: DaemonWorkerListenerConfiguration? = nil
    ) {
        self.schemaVersion = 1
        self.kind = "daemonLifecycleOwnership"
        self.installationID = installationID
        self.generation = generation
        self.label = layout.label
        self.domain = layout.domain
        self.propertyListPath = layout.propertyListPath
        self.propertyListSHA256 = propertyListSHA256
        self.daemonExecutablePath = daemonExecutablePath
        self.configPath = configPath
        self.workerListener = workerListener
        self.desiredLoaded = desiredLoaded
        self.disabled = disabled
        self.updatedAt = updatedAt
    }

    func validate(layout: DaemonLifecycleLayout) throws {
        guard schemaVersion == 1,
              kind == "daemonLifecycleOwnership",
              isCanonicalLifecycleUUID(installationID),
              generation > 0,
              label == layout.label,
              domain == layout.domain,
              propertyListPath == layout.propertyListPath,
              propertyListSHA256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              daemonExecutablePath == (try? HostwrightLocalPathResolver.normalizedAbsolutePath(
                daemonExecutablePath,
                role: "managed daemon executable"
              )),
              configPath == (try? HostwrightLocalPathResolver.normalizedAbsolutePath(
                configPath,
                role: "managed daemon configuration"
              )),
              ISO8601DateFormatter().date(from: updatedAt) != nil,
              !(disabled && desiredLoaded) else {
            throw DaemonLifecycleError.conflict("the ownership record is invalid")
        }
    }

    func replacing(
        desiredLoaded: Bool? = nil,
        disabled: Bool? = nil,
        updatedAt: String
    ) -> Self {
        Self(
            installationID: installationID,
            generation: generation,
            layout: DaemonLifecycleLayout(
                homeDirectory: URL(fileURLWithPath: propertyListPath)
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .deletingLastPathComponent().path,
                userID: UInt32(domain.split(separator: "/").last.flatMap { UInt32($0) } ?? geteuid())
            ),
            propertyListSHA256: propertyListSHA256,
            daemonExecutablePath: daemonExecutablePath,
            configPath: configPath,
            desiredLoaded: desiredLoaded ?? self.desiredLoaded,
            disabled: disabled ?? self.disabled,
            updatedAt: updatedAt,
            workerListener: workerListener
        )
    }
}
