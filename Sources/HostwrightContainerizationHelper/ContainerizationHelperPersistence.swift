import Containerization
import CryptoKit
import Darwin
import Foundation
import HostwrightNetworking
import HostwrightRuntime
import HostwrightStorage

struct ContainerizationHelperLogSlice: Equatable, Sendable {
    let data: Data
    let startOffset: UInt64
    let endOffset: UInt64
    let atCurrentEnd: Bool
}

enum ContainerizationHelperPersistenceError: Error, Equatable {
    case pathMustBeAbsolute
    case pathNotNormalized
    case unsafeParent
    case unsafeDirectory
    case unsafeFile
    case invalidRecord
    case inputTooLarge
    case operationFailed
}

enum ContainerizationHelperPersistedPhase: String, Codable, Sendable {
    case preparedCreate = "prepared-create"
    case created
    case preparedStart = "prepared-start"
    case running
    case preparedRestart = "prepared-restart"
    case stopped
    case preparedDelete = "prepared-delete"
    case failed
}

struct ContainerizationHelperPersistedRecord: Codable, Sendable {
    let resourceIdentifier: String
    let resourceUUID: String
    let projectUUID: String
    let logicalServiceName: String?
    let image: ContainerizationHelperImageEvidence
    let cpuCount: Int?
    let memoryBytes: UInt64?
    var allocationVerified: Bool?
    var command: [String]
    var environment: [RuntimeInventoryEnvironmentEntry]
    var labels: [RuntimeInventoryLabel]
    var workingDirectory: String?
    var user: String?
    var volumeBindings: [ContainerVolumeLease.Binding]?
    let volumeMounts: [RuntimeInventoryMount]?
    let desiredNetworks: [RuntimeDesiredNetworkAttachment]?
    var networkPolicy: HostwrightServiceNetworkPolicy?
    var networkPolicyGeneration: Int?
    var networkPolicySHA256: String?
    var networkPolicyVerified: Bool?
    var mutationContext: RuntimeMutationContext
    var previousMutationContexts: [RuntimeMutationContext]?
    var runtimeInstanceID: String?
    var hasStartedInstance: Bool?
    var startOperationID: String?
    var initExit: RuntimeInventoryInitExit?
    var runTimeoutSeconds: Int64?
    var phase: ContainerizationHelperPersistedPhase
    var failureCategory: String?

    init(
        request: ContainerizationHelperCreatePayload,
        context: RuntimeMutationContext
    ) {
        resourceIdentifier = request.resourceIdentifier
        resourceUUID = request.resourceUUID.lowercased()
        projectUUID = request.projectUUID.lowercased()
        logicalServiceName = request.logicalServiceName
        volumeMounts = request.volumeMounts.isEmpty ? nil : request.volumeMounts
        image = request.image
        cpuCount = request.cpuCount
        memoryBytes = request.memoryBytes
        allocationVerified = nil
        command = request.command
        environment = request.environment
        labels = request.labels
        workingDirectory = nil
        user = nil
        desiredNetworks = request.networks
        networkPolicy = request.networkPolicy
        networkPolicyGeneration = nil
        networkPolicySHA256 = nil
        networkPolicyVerified = nil
        mutationContext = context
        previousMutationContexts = nil
        runtimeInstanceID = UUID().uuidString.lowercased()
        hasStartedInstance = false
        startOperationID = nil
        initExit = nil
        phase = .preparedCreate
        failureCategory = nil
    }
    func requireStopWitness(
        _ witness: RuntimeStopWitness, prior: RuntimeInventoryOwnershipEvidence,
        expectedOwnership: RuntimeInventoryOwnershipEvidence?, context: RuntimeMutationContext, allowed: Bool
    ) throws {
        let isRetry = mutationContext == context && previousMutationContexts?.last?.fencingToken == witness.sourceFencingToken
        guard allowed, witness.isValid, phase == .running, runtimeInstanceID == witness.runtimeInstanceID,
              expectedOwnership == prior, context.fencingToken != witness.sourceFencingToken,
              prior.fencingToken == witness.sourceFencingToken || isRetry else {
            throw ContainerizationHelperBackendError.conflict("the exact running container instance changed before stop")
        }
    }

    func startRuntimeInstanceID(expectedExit: RuntimeExitedInstance?, context: RuntimeMutationContext) throws -> String {
        if let expectedExit {
            guard let successor = expectedExit.restartSuccessorID(resourceUUID: resourceUUID, operationID: context.operationID) else {
                throw ContainerizationHelperBackendError.conflict("the exited restart successor could not be derived")
            }
            return successor
        }
        if hasStartedInstance == false, let runtimeInstanceID { return runtimeInstanceID }
        return UUID().uuidString.lowercased()
    }

}

final class ContainerizationHelperStateStore: @unchecked Sendable {
    static let maximumRecordBytes = 1 * 1_024 * 1_024
    static let maximumPreviousMutationContexts = 1_024
    static let maximumMutationHistoryBytes = 512 * 1_024
    static let maximumLogBytes = 8 * 1_024 * 1_024

    private let afterRecordRename: @Sendable () throws -> Void
    let rootURL: URL
    let recordsURL: URL
    let logsURL: URL

    init(rootURL: URL, afterRecordRename: @escaping @Sendable () throws -> Void = {}) throws {
        self.afterRecordRename = afterRecordRename
        try Self.validateNormalizedAbsolute(rootURL)
        self.rootURL = rootURL
        self.recordsURL = rootURL.appendingPathComponent("records", isDirectory: true)
        self.logsURL = rootURL.appendingPathComponent("logs", isDirectory: true)
        try Self.preparePrivateDirectory(rootURL)
        try Self.preparePrivateDirectory(recordsURL)
        try Self.preparePrivateDirectory(logsURL)
    }

    private static func validMutationHistory(_ record: ContainerizationHelperPersistedRecord) -> Bool {
        guard record.mutationContext.validationIssue == nil,
              record.volumeMounts?.count == record.volumeBindings?.count,
              record.startOperationID.map(RuntimeInventoryInitExit.isValidOperationID) ?? true else { return false }
        if let timeout = record.runTimeoutSeconds {
            guard ContainerizationHelperRunPayload.timeoutRange.contains(timeout), record.hasStartedInstance == true else {
                return false
            }
        }
        if let exit = record.initExit {
            guard let instance = record.runtimeInstanceID, record.phase == .stopped, record.hasStartedInstance == true,
                  exit.operationID == record.startOperationID,
                  RuntimeExitedInstance(runtimeInstanceID: instance, initExit: exit).isValid else { return false }
        }
        let history = record.previousMutationContexts ?? []
        guard history.count <= maximumPreviousMutationContexts,
              Set(history.map(\.fencingToken)).count == history.count,
              Set(history.map(\.operationID)).count == history.count,
              history.allSatisfy({
                  $0.validationIssue == nil && $0.resourceUUID == record.mutationContext.resourceUUID &&
                      $0.resourceGeneration == record.mutationContext.resourceGeneration &&
                      $0.projectResourceUUID == record.mutationContext.projectResourceUUID &&
                      $0.projectGeneration == record.mutationContext.projectGeneration &&
                      $0.providerID == record.mutationContext.providerID &&
                      $0.providerGeneration == record.mutationContext.providerGeneration &&
                      $0.fencingToken != record.mutationContext.fencingToken &&
                      $0.operationID != record.mutationContext.operationID
              }),
              let bytes = try? JSONEncoder().encode(history),
              bytes.count <= maximumMutationHistoryBytes else { return false }
        return true
    }

    private static func validAllocation(_ record: ContainerizationHelperPersistedRecord) -> Bool {
        if record.cpuCount == nil && record.memoryBytes == nil {
            return record.allocationVerified != true
        }
        return ContainerizationHelperResourceAllocation.isValid(
            cpuCount: record.cpuCount, memoryBytes: record.memoryBytes
        )
    }

    func loadRecords() throws -> [ContainerizationHelperPersistedRecord] {
        let names = try FileManager.default.contentsOfDirectory(atPath: recordsURL.path).sorted()
        var records: [ContainerizationHelperPersistedRecord] = []
        var seenIdentifiers = Set<String>()
        let decoder = JSONDecoder()

        for name in names {
            guard name.hasSuffix(".json"),
                  name.range(of: "^[a-f0-9]{64}\\.json$", options: .regularExpression) != nil else {
                throw ContainerizationHelperPersistenceError.unsafeFile
            }
            let fileURL = recordsURL.appendingPathComponent(name, isDirectory: false)
            let metadata = try Self.requirePrivateRegularFile(fileURL)
            guard metadata.st_size >= 0,
                  metadata.st_size <= Self.maximumRecordBytes else {
                throw ContainerizationHelperPersistenceError.inputTooLarge
            }
            let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            let record: ContainerizationHelperPersistedRecord
            do {
                record = try decoder.decode(ContainerizationHelperPersistedRecord.self, from: data)
            } catch {
                throw ContainerizationHelperPersistenceError.invalidRecord
            }
            guard Self.validAllocation(record), Self.validMutationHistory(record),
                  Self.validResourceIdentifier(record.resourceIdentifier),
                  Self.digest(record.resourceIdentifier) + ".json" == name,
                  seenIdentifiers.insert(record.resourceIdentifier).inserted else {
                throw ContainerizationHelperPersistenceError.invalidRecord
            }
            records.append(record)
        }
        return records.sorted { $0.resourceIdentifier < $1.resourceIdentifier }
    }

    func save(_ record: ContainerizationHelperPersistedRecord) throws {
        guard Self.validAllocation(record), Self.validMutationHistory(record),
              Self.validResourceIdentifier(record.resourceIdentifier) else {
            throw ContainerizationHelperPersistenceError.invalidRecord
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(record)
        } catch {
            throw ContainerizationHelperPersistenceError.invalidRecord
        }
        guard data.count <= Self.maximumRecordBytes else {
            throw ContainerizationHelperPersistenceError.inputTooLarge
        }

        try saveAtomically(data, at: recordURL(for: record.resourceIdentifier), afterRename: afterRecordRename)
    }

    func recordRunCreateDeadline(_ deadline: Int64) throws {
        guard deadline > 0 else { throw ContainerizationHelperPersistenceError.invalidRecord }
        if deadline <= (try runCreateDeadline()) { return try syncDirectory(rootURL) }
        try saveAtomically(Data(String(deadline).utf8), at: runCreateDeadlineURL)
    }

    func runCreateDeadline() throws -> Int64 {
        let url = runCreateDeadlineURL
        var metadata = stat()
        if lstat(url.path, &metadata) != 0 {
            guard errno == ENOENT else { throw ContainerizationHelperPersistenceError.operationFailed }
            return 0
        }
        let size = try Self.requirePrivateRegularFile(url).st_size
        guard (1...19).contains(size),
              let deadline = Int64(String(decoding: try Data(contentsOf: url), as: UTF8.self)), deadline > 0 else {
            throw ContainerizationHelperPersistenceError.invalidRecord
        }
        return deadline
    }

    private var runCreateDeadlineURL: URL { rootURL.appendingPathComponent("run-create-deadline", isDirectory: false) }

    private func saveAtomically(_ data: Data, at finalURL: URL, afterRename: () throws -> Void = {}) throws {
        let directory = finalURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: finalURL.path) {
            _ = try Self.requirePrivateRegularFile(finalURL)
        }
        let temporaryURL = directory.appendingPathComponent(
            ".write-\(UUID().uuidString.lowercased())",
            isDirectory: false
        )
        let descriptor = Darwin.open(
            temporaryURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw ContainerizationHelperPersistenceError.operationFailed
        }
        var removeTemporary = true
        defer {
            Darwin.close(descriptor)
            if removeTemporary {
                _ = unlink(temporaryURL.path)
            }
        }
        try Self.writeAll(data, to: descriptor)
        guard fsync(descriptor) == 0,
              rename(temporaryURL.path, finalURL.path) == 0 else {
            throw ContainerizationHelperPersistenceError.operationFailed
        }
        removeTemporary = false
        try afterRename()
        try syncDirectory(directory)
    }

    func removeRecord(resourceIdentifier: String) throws {
        let fileURL = recordURL(for: resourceIdentifier)
        var metadata = stat()
        if lstat(fileURL.path, &metadata) != 0 {
            guard errno == ENOENT else {
                throw ContainerizationHelperPersistenceError.operationFailed
            }
            return
        }
        _ = try Self.requirePrivateRegularFile(fileURL)
        guard unlink(fileURL.path) == 0 else {
            throw ContainerizationHelperPersistenceError.operationFailed
        }
        try syncDirectory(recordsURL)
    }

    func logWriter(resourceIdentifier: String) throws -> any Writer {
        guard Self.validResourceIdentifier(resourceIdentifier) else {
            throw ContainerizationHelperPersistenceError.invalidRecord
        }
        return ContainerizationHelperBoundedLogWriter(
            fileURL: logURL(for: resourceIdentifier),
            maximumBytes: Self.maximumLogBytes
        )
    }

    func readLog(resourceIdentifier: String, lineLimit: Int) throws -> String {
        guard (1...10_000).contains(lineLimit) else {
            throw ContainerizationHelperPersistenceError.invalidRecord
        }
        let fileURL = logURL(for: resourceIdentifier)
        var metadata = stat()
        if lstat(fileURL.path, &metadata) != 0 {
            guard errno == ENOENT else {
                throw ContainerizationHelperPersistenceError.operationFailed
            }
            return ""
        }
        metadata = try Self.requirePrivateRegularFile(fileURL)
        guard metadata.st_size >= 0,
              metadata.st_size <= Self.maximumLogBytes else {
            throw ContainerizationHelperPersistenceError.inputTooLarge
        }
        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        let start = Self.tailStart(in: data, lineLimit: lineLimit)
        return String(decoding: data[start...], as: UTF8.self)
    }

    func readLogSlice(
        resourceIdentifier: String,
        lineLimit: Int,
        cursor: UInt64?,
        startAtEnd: Bool,
        maximumBytes: Int
    ) throws -> ContainerizationHelperLogSlice {
        guard Self.validResourceIdentifier(resourceIdentifier),
              (1...10_000).contains(lineLimit),
              (1...RuntimeStreamEnvelope.maximumChunkBytes).contains(maximumBytes),
              cursor == nil || !startAtEnd,
              cursor.map({ $0 <= UInt64(Int.max) }) ?? true else {
            throw ContainerizationHelperPersistenceError.invalidRecord
        }

        let fileURL = logURL(for: resourceIdentifier)
        var metadata = stat()
        if lstat(fileURL.path, &metadata) != 0 {
            guard errno == ENOENT,
                  cursor == nil || cursor == 0 else {
                throw ContainerizationHelperPersistenceError.invalidRecord
            }
            return ContainerizationHelperLogSlice(
                data: Data(),
                startOffset: 0,
                endOffset: 0,
                atCurrentEnd: true
            )
        }
        metadata = try Self.requirePrivateRegularFile(fileURL)
        guard metadata.st_size >= 0,
              metadata.st_size <= Self.maximumLogBytes else {
            throw ContainerizationHelperPersistenceError.inputTooLarge
        }

        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        let start: Int
        if startAtEnd {
            start = data.count
        } else if let cursor {
            let value = Int(cursor)
            guard value <= data.count else {
                throw ContainerizationHelperPersistenceError.invalidRecord
            }
            start = value
        } else {
            start = Self.tailStart(in: data, lineLimit: lineLimit)
        }

        let lowerBound: Int
        let upperBound: Int
        if startAtEnd {
            lowerBound = data.count
            upperBound = data.count
        } else if cursor == nil {
            upperBound = data.count
            lowerBound = max(start, upperBound - maximumBytes)
        } else {
            lowerBound = start
            upperBound = min(data.count, start + maximumBytes)
        }
        return ContainerizationHelperLogSlice(
            data: Data(data[lowerBound..<upperBound]),
            startOffset: UInt64(lowerBound),
            endOffset: UInt64(upperBound),
            atCurrentEnd: upperBound == data.count
        )
    }

    func removeLog(resourceIdentifier: String) throws {
        let fileURL = logURL(for: resourceIdentifier)
        var metadata = stat()
        if lstat(fileURL.path, &metadata) != 0 {
            guard errno == ENOENT else {
                throw ContainerizationHelperPersistenceError.operationFailed
            }
            return
        }
        _ = try Self.requirePrivateRegularFile(fileURL)
        guard unlink(fileURL.path) == 0 else {
            throw ContainerizationHelperPersistenceError.operationFailed
        }
        try syncDirectory(logsURL)
    }

    func logURL(for resourceIdentifier: String) -> URL {
        logsURL.appendingPathComponent(Self.digest(resourceIdentifier) + ".log", isDirectory: false)
    }

    private func recordURL(for resourceIdentifier: String) -> URL {
        recordsURL.appendingPathComponent(Self.digest(resourceIdentifier) + ".json", isDirectory: false)
    }

    private func syncDirectory(_ directory: URL) throws {
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw ContainerizationHelperPersistenceError.operationFailed
        }
        defer { Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw ContainerizationHelperPersistenceError.operationFailed
        }
    }

    static func preparePrivateDirectory(_ directoryURL: URL) throws {
        try validateNormalizedAbsolute(directoryURL)
        let parent = directoryURL.deletingLastPathComponent()
        var parentMetadata = stat()
        guard lstat(parent.path, &parentMetadata) == 0,
              (parentMetadata.st_mode & S_IFMT) == S_IFDIR,
              parentMetadata.st_uid == geteuid(),
              parentMetadata.st_mode & (S_IWGRP | S_IWOTH | S_ISUID | S_ISGID) == 0 else {
            throw ContainerizationHelperPersistenceError.unsafeParent
        }

        var metadata = stat()
        if lstat(directoryURL.path, &metadata) != 0 {
            guard errno == ENOENT,
                  mkdir(directoryURL.path, S_IRWXU) == 0,
                  chmod(directoryURL.path, S_IRWXU) == 0,
                  lstat(directoryURL.path, &metadata) == 0 else {
                throw ContainerizationHelperPersistenceError.unsafeDirectory
            }
        }
        guard (metadata.st_mode & S_IFMT) == S_IFDIR,
              metadata.st_uid == geteuid(),
              metadata.st_mode & (S_IRWXG | S_IRWXO | S_ISUID | S_ISGID | S_ISTXT) == 0,
              metadata.st_mode & S_IRWXU == S_IRWXU else {
            throw ContainerizationHelperPersistenceError.unsafeDirectory
        }
    }

    static func requirePrivateRegularFile(_ fileURL: URL) throws -> stat {
        var metadata = stat()
        guard lstat(fileURL.path, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == geteuid(),
              metadata.st_nlink == 1,
              metadata.st_mode & (S_IRWXG | S_IRWXO | S_ISUID | S_ISGID | S_ISTXT) == 0,
              metadata.st_mode & S_IRUSR != 0,
              metadata.st_mode & S_IWUSR != 0 else {
            throw ContainerizationHelperPersistenceError.unsafeFile
        }
        return metadata
    }

    static func validResourceIdentifier(_ value: String) -> Bool {
        value.utf8.count <= LinuxContainer.maxIDLength &&
            value.range(
                of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$",
                options: .regularExpression
            ) != nil
    }

    static func validateNormalizedAbsolute(_ url: URL) throws {
        guard url.path.hasPrefix("/") else {
            throw ContainerizationHelperPersistenceError.pathMustBeAbsolute
        }
        guard url.standardizedFileURL.path == url.path else {
            throw ContainerizationHelperPersistenceError.pathNotNormalized
        }
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func tailStart(in data: Data, lineLimit: Int) -> Int {
        guard !data.isEmpty else { return 0 }
        let bytes = [UInt8](data)
        var boundary = bytes.last == 0x0a ? bytes.count - 1 : bytes.count
        var remaining = lineLimit
        while remaining > 0 {
            guard boundary > 0,
                  let newline = bytes[..<boundary].lastIndex(of: 0x0a) else {
                return 0
            }
            remaining -= 1
            if remaining == 0 {
                return newline + 1
            }
            boundary = newline
        }
        return 0
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if written < 0 && errno == EINTR {
                    continue
                }
                guard written > 0 else {
                    throw ContainerizationHelperPersistenceError.operationFailed
                }
                offset += written
            }
        }
    }
}

final class ContainerizationHelperBoundedLogWriter: Writer, @unchecked Sendable {
    private let fileURL: URL
    private let maximumBytes: Int
    private let lock = NSLock()

    init(fileURL: URL, maximumBytes: Int) {
        self.fileURL = fileURL
        self.maximumBytes = maximumBytes
    }

    func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }

        let descriptor = Darwin.open(
            fileURL.path,
            O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw ContainerizationHelperPersistenceError.operationFailed
        }
        defer { Darwin.close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == geteuid(),
              metadata.st_nlink == 1,
              metadata.st_mode & (S_IRWXG | S_IRWXO | S_ISUID | S_ISGID | S_ISTXT) == 0,
              metadata.st_size >= 0 else {
            throw ContainerizationHelperPersistenceError.unsafeFile
        }
        let remaining = max(0, maximumBytes - Int(metadata.st_size))
        guard remaining > 0 else { return }
        let bounded = data.prefix(remaining)
        try bounded.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if written < 0 && errno == EINTR {
                    continue
                }
                guard written > 0 else {
                    throw ContainerizationHelperPersistenceError.operationFailed
                }
                offset += written
            }
        }
    }

    func close() throws {}
}
