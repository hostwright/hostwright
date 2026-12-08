import Foundation

public struct UnavailableKeychainSecretStore: SecretStore {
    public init() {}

    public func readString(reference: HostwrightSecretReference) throws -> String {
        throw SecretStoreError.backendUnavailable(
            "Live macOS Keychain access is not enabled for noninteractive Hostwright commands. Configure a separately approved secret backend before resolving \(reference.redactedDescription)."
        )
    }
}

public struct UnavailableKeychainSecretManager: SecretManager {
    public init() {}

    public func readString(reference: HostwrightSecretReference) throws -> String {
        throw unavailable(reference)
    }

    public func create(
        reference: HostwrightSecretReference,
        value: HostwrightSecretValue,
        itemID: UUID
    ) throws -> SecretMetadata {
        throw unavailable(reference)
    }

    public func update(
        reference: HostwrightSecretReference,
        value: HostwrightSecretValue,
        expectedItemID: UUID
    ) throws -> SecretMetadata {
        throw unavailable(reference)
    }

    public func listMetadata() throws -> [SecretMetadata] {
        throw SecretStoreError.backendUnavailable(
            "Live macOS Keychain management is not enabled."
        )
    }

    public func check(reference: HostwrightSecretReference) throws -> SecretMetadata {
        throw unavailable(reference)
    }

    public func delete(
        reference: HostwrightSecretReference,
        expectedItemID: UUID
    ) throws {
        throw unavailable(reference)
    }

    private func unavailable(
        _ reference: HostwrightSecretReference
    ) -> SecretStoreError {
        .backendUnavailable(
            "Live macOS Keychain management is not enabled for \(reference.redactedDescription)."
        )
    }
}
