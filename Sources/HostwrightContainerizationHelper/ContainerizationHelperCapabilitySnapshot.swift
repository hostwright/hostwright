import CryptoKit
import Darwin
import Foundation
import HostwrightCore
import HostwrightRuntime

enum ContainerizationHelperCapabilitySnapshot {
    static func make() throws -> RuntimeCapabilitySnapshot {
        let helperFingerprint = try executableFingerprint()
        let protocolFingerprint = SHA256.hash(data: Data("hostwright.containerization-helper.protocol.v1".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return RuntimeCapabilitySnapshot(
            descriptor: RuntimeProviderDescriptor(
                providerID: .appleContainerization,
                components: [
                    RuntimeProviderComponent(
                        identifier: .appleContainerizationHelper,
                        version: HostwrightIdentity.version,
                        build: "runtime-provider-v2",
                        fingerprint: helperFingerprint
                    ),
                    RuntimeProviderComponent(
                        identifier: .containerizationHelperProtocolV1,
                        version: RuntimeProviderCapabilityContract.helperProtocolVersion,
                        build: "canonical-json-v1",
                        fingerprint: protocolFingerprint
                    ),
                    RuntimeProviderComponent(
                        identifier: .appleContainerizationFramework,
                        version: ContainerizationHelperConfiguration.frameworkVersion,
                        build: ContainerizationRuntimeAssetContract.frameworkRevision,
                        fingerprint: ContainerizationRuntimeAssetContract.frameworkRevision
                    )
                ],
                minimumMacOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion,
                supportedArchitectures: [.arm64]
            ),
            host: RuntimeProviderHostPlatform(
                macOSVersion: RuntimeProviderMacOSVersion(
                    major: version.majorVersion,
                    minor: version.minorVersion,
                    patch: version.patchVersion
                ),
                macOSBuild: operatingSystemBuild(),
                architecture: .arm64
            ),
            features: RuntimeProviderFeature.knownValues.map { feature in
                let implemented: Set<RuntimeProviderFeature> = [
                    .observation,
                    .lifecycle,
                    .processControl,
                    .streaming,
                    .images,
                    .networks,
                    .cancellation,
                    .timeouts,
                    .errors,
                    .cleanup
                ]
                return implemented.contains(feature)
                    ? RuntimeProviderFeatureStatus(
                        feature: feature,
                        state: .available,
                        reason: .implemented
                    )
                    : RuntimeProviderFeatureStatus(
                        feature: feature,
                        state: .unavailable,
                        reason: .notImplemented
                    )
            } + [.init(feature: .pinnedImagePull, state: .available, reason: .implemented)]
        )
    }

    private static func executableFingerprint() throws -> String {
        guard let executableURL = Bundle.main.executableURL else {
            throw ContainerizationHelperConfigurationError.unsafeAsset
        }
        let data = try Data(contentsOf: executableURL, options: [.mappedIfSafe])
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func operatingSystemBuild() -> String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else {
            return "unknown"
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else {
            return "unknown"
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
