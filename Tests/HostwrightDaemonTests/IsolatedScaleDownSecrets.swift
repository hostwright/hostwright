#if HOSTWRIGHT_TEST_RUNTIME
import Darwin
import Foundation
import HostwrightCluster
import HostwrightSecrets
@testable import HostwrightState
import Security
import XCTest

/// Only the explicitly supplied disposable worker store is eligible for this live test.
struct IsolatedScaleDownSecrets {
    let keychain: SecKeychain

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["HOSTWRIGHT_RUN_ISOLATED_WORKER_KEYCHAIN"] == "1",
                          "Requires an isolated account with a disposable file Keychain.")
        let path = try XCTUnwrap(environment["HOSTWRIGHT_WORKER_TEST_KEYCHAIN"])
        let url = URL(fileURLWithPath: path)
        var info = stat()
        guard path.hasPrefix("/"), url.lastPathComponent == "hostwright-worker-test.keychain-db",
              url.resolvingSymlinksInPath().path == path, lstat(path, &info) == 0,
              info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_mode & 0o077 == 0 else { throw POSIXError(.EPERM) }
        var opened: SecKeychain?
        guard path.withCString({ SecKeychainOpen($0, &opened) }) == errSecSuccess, let opened else {
            throw POSIXError(.EACCES)
        }
        var status: SecKeychainStatus = 0
        guard SecKeychainGetStatus(opened, &status) == errSecSuccess,
              status & UInt32(kSecUnlockStateStatus) != 0 else { throw POSIXError(.EACCES) }
        keychain = opened
    }

    func installedItems(
        in store: SQLiteStateStore, retained: String, departing: String, expected: HostwrightSecretValue
    ) throws -> Items {
        func item(_ workload: String) throws -> UUID {
            let rows = try store.withValidatedConnection(readOnly: true) {
                try $0.query("SELECT binding_uuid FROM cluster_secret_bindings WHERE workload_uuid = ? AND phase = 'installed'",
                             bindings: [.text(workload)])
            }
            guard rows.count == 1, let raw = rows[0][0], let id = UUID(uuidString: raw) else {
                throw POSIXError(.EINVAL)
            }
            return id
        }
        let items = try Items(store: MacOSKeychainSecretStore(keychain: keychain),
                              retained: item(retained), departing: item(departing))
        XCTAssertNotEqual(items.retained, items.departing)
        try items.requireRetainedValue(expected)
        XCTAssertTrue(try items.read(items.departing).utf8Data == expected.utf8Data)
        return items
    }

    struct Items: Sendable {
        let store: MacOSKeychainSecretStore
        let retained: UUID
        let departing: UUID

        fileprivate func read(_ id: UUID) throws -> HostwrightSecretValue {
            try store.readManagedValue(reference: ClusterWorkerSecretItem.reference(id), expectedItemID: id)
        }

        func requireRetainedValue(_ expected: HostwrightSecretValue) throws {
            XCTAssertTrue(try read(retained).utf8Data == expected.utf8Data)
        }

        private func requireAbsent(_ id: UUID) throws {
            do {
                _ = try read(id)
                XCTFail("Revoked worker binding still has a managed credential.")
            } catch SecretStoreError.notFound {}
        }

        func requireDepartedAbsent() throws { try requireAbsent(departing) }
        func requireBothAbsent() throws {
            try requireAbsent(retained)
            try requireAbsent(departing)
        }
    }
}

struct ScaleDownSecretScan {
    private let patterns: [Data]

    init(value: HostwrightSecretValue) {
        let text = value.dataString()
        patterns = [value.utf8Data, value.utf8Data.base64EncodedData(),
                    Data(text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }),
                    Data(text.utf16.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] })]
    }

    func check(_ data: Data) {
        XCTAssertFalse(data.isEmpty)
        XCTAssertFalse(patterns.contains { data.range(of: $0) != nil }, "Secret encoding present in evidence.")
    }

    func checkStores(_ stores: [SQLiteStateStore]) throws {
        for store in stores {
            let export = try store.diagnostics.loadExport(query: .init(
                projectID: nil, manifest: nil, generatedAt: ISO8601DateFormatter().string(from: Date())
            ))
            check(Data(try export.jsonString().utf8))
            let events = try store.events.loadAll()
            XCTAssertFalse(events.isEmpty)
            for event in events { check(Data(event.payloadJSONRedacted.utf8)) }
            check(try Data(contentsOf: URL(fileURLWithPath: store.path)))
            for suffix in ["-wal", "-journal", "-shm"] {
                let path = store.path + suffix
                if FileManager.default.fileExists(atPath: path) {
                    let data = try Data(contentsOf: URL(fileURLWithPath: path))
                    if !data.isEmpty { check(data) }
                }
            }
        }
    }
}
#endif
