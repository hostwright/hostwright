import Containerization
import CryptoKit
import Darwin
import Foundation
import HostwrightCore
import HostwrightRuntime
import Security

/// Qualification preparation only. This never contacts a helper or starts a VM.
enum RuntimeQualificationSDKSeeder {
    struct Options {
        let config: URL
        let configDigest: String
        let images: [ImageBinding]
        let imageSet: URL?
        let imageSetDigest: String?
    }

    struct ImageBinding: Codable {
        let layout: String
        let layoutDigest: String
        let reference: String
        let descriptorDigest: String?
        let variantDigest: String

        var layoutURL: URL { URL(fileURLWithPath: layout, isDirectory: true) }
    }

    private struct ImageSet: Decodable {
        let schemaVersion: Int
        let images: [ImageBinding]
    }

    static func parse(_ arguments: [String]) throws -> Options {
        let common: Set = ["--config", "--config-sha256"]
        let single = common.union(["--layout", "--layout-sha256", "--reference", "--descriptor", "--variant"])
        let batch = common.union(["--image-set", "--image-set-sha256"])
        let keys = single.union(batch)
        var values: [String: String] = [:]
        guard arguments.count == single.count * 2 || arguments.count == batch.count * 2 else {
            throw RuntimeQualificationCommandError.usage("sdk-seed requires exact config and image input bindings")
        }
        for index in stride(from: 0, to: arguments.count, by: 2) {
            guard keys.contains(arguments[index]), values[arguments[index]] == nil else { throw RuntimeQualificationCommandError.usage("duplicate or unknown sdk-seed argument") }
            values[arguments[index]] = arguments[index + 1]
        }
        guard let configPath = values["--config"], configPath.hasPrefix("/"),
              let configDigest = values["--config-sha256"], validDigest(configDigest) else {
            throw RuntimeQualificationCommandError.usage("invalid sdk-seed configuration binding")
        }
        let config = URL(fileURLWithPath: configPath)
        if Set(values.keys) == single {
            let image = ImageBinding(
                layout: values["--layout"]!, layoutDigest: values["--layout-sha256"]!,
                reference: values["--reference"]!, descriptorDigest: values["--descriptor"]!,
                variantDigest: values["--variant"]!
            )
            try validate(image)
            return Options(config: config, configDigest: configDigest, images: [image], imageSet: nil, imageSetDigest: nil)
        }
        guard Set(values.keys) == batch, let path = values["--image-set"], path.hasPrefix("/"),
              let expected = values["--image-set-sha256"], validDigest(expected) else {
            throw RuntimeQualificationCommandError.usage("invalid sdk-seed image-set binding")
        }
        let url = URL(fileURLWithPath: path)
        let bytes = try readSafe(url, maximumBytes: 64 * 1_024)
        guard digest(bytes) == expected,
              let set = try? JSONDecoder().decode(ImageSet.self, from: bytes),
              set.schemaVersion == 1, (1...32).contains(set.images.count),
              Set(set.images.map(\.reference)).count == set.images.count else {
            throw RuntimeQualificationCommandError.blocked("invalid or changed SDK image set")
        }
        for image in set.images {
            try validate(image)
            let pin = image.reference.split(separator: "@", omittingEmptySubsequences: false)
            guard pin.count == 2,
                  pin[1] == image.variantDigest || image.descriptorDigest == String(pin[1]) else {
                throw RuntimeQualificationCommandError.blocked("SDK image-set reference must pin its declared image digest")
            }
        }
        return Options(config: config, configDigest: configDigest, images: set.images, imageSet: url, imageSetDigest: expected)
    }

    private static func validate(_ image: ImageBinding) throws {
        guard image.layout.hasPrefix("/"), validDigest(image.layoutDigest),
              (try? RuntimeImageLifecycleContract.validatedReference(image.reference)) != nil,
              image.descriptorDigest.map({ (try? RuntimeImageLifecycleContract.validatedDigest($0)) != nil }) ?? true,
              (try? RuntimeImageLifecycleContract.validatedDigest(image.variantDigest)) != nil else {
            throw RuntimeQualificationCommandError.usage("invalid sdk-seed image binding")
        }
    }

    static func run(arguments: [String]) async -> RuntimeQualificationCommandResult {
        do {
            let options = try parse(arguments)
            let configurationData = try readSafe(options.config, privateFile: true)
            guard digest(configurationData) == options.configDigest,
                  let config = try JSONSerialization.jsonObject(with: configurationData) as? [String: Any],
                  config["schema"] as? Int == 1, config["framework"] as? String == ContainerizationRuntimeAssetContract.frameworkVersion,
                  config["initImageReference"] as? String == ContainerizationRuntimeAssetContract.initImageReference,
                  config["initImageDescriptorDigest"] as? String == ContainerizationRuntimeAssetContract.initImageDescriptorDigest,
                  config["initImageVariantDigest"] as? String == ContainerizationRuntimeAssetContract.initImageVariantDigest,
                  let rootPath = config["dataRootPath"] as? String,
                  let runtimePath = config["runtimeDirectoryPath"] as? String,
                  let kernelPath = config["kernelPath"] as? String,
                  let kernelDigest = config["kernelSHA256"] as? String,
                  let initPath = config["initImageLayoutPath"] as? String else { throw RuntimeQualificationCommandError.blocked("SDK configuration binding/schema/framework mismatch") }
            let root = URL(fileURLWithPath: rootPath, isDirectory: true)
            let runtime = URL(fileURLWithPath: runtimePath, isDirectory: true)
            try safeAncestry(root, allowMissingLeaf: true)
            try safeAncestry(runtime, allowMissingLeaf: true)
            for image in options.images {
                try safeAncestry(image.layoutURL, allowMissingLeaf: false)
            }
            let kernelBytes = try readSafe(URL(fileURLWithPath: kernelPath))
            guard rootPath.hasPrefix("/"), runtimePath.hasPrefix("/"),
                  !FileManager.default.fileExists(atPath: root.path), root.path != "/",
                  !overlap(root, runtime), !overlap(root, options.config),
                  options.images.allSatisfy({ !overlap(root, $0.layoutURL) }),
                  options.imageSet.map({ !overlap(root, $0) }) ?? true,
                  !overlap(root, URL(fileURLWithPath: initPath, isDirectory: true)),
                  !overlap(root, URL(fileURLWithPath: kernelPath)),
                  kernelDigest == ContainerizationRuntimeAssetContract.kernelSHA256,
                  Int64(kernelBytes.count) == ContainerizationRuntimeAssetContract.kernelSize,
                  digest(kernelBytes) == kernelDigest else {
                throw RuntimeQualificationCommandError.blocked("SDK seed root exists, overlaps inputs/runtime, or kernel binding changed")
            }
            let initRoot = URL(fileURLWithPath: initPath, isDirectory: true)
            let expectedBlobs: [(String, Int64)] = [
                (ContainerizationRuntimeAssetContract.initImageManifestDigest, ContainerizationRuntimeAssetContract.initImageManifestSize),
                (ContainerizationRuntimeAssetContract.initImageConfigurationDigest, ContainerizationRuntimeAssetContract.initImageConfigurationSize),
                (ContainerizationRuntimeAssetContract.initImageLayerDigest, ContainerizationRuntimeAssetContract.initImageLayerSize)
            ]
            for (expected, expectedSize) in expectedBlobs {
                let bytes = try readSafe(initRoot.appendingPathComponent("blobs/sha256/" + expected))
                guard Int64(bytes.count) == expectedSize, digest(bytes) == expected else {
                    throw RuntimeQualificationCommandError.blocked("SDK init image blob binding mismatch")
                }
            }
            for (name, expectedDigest, expectedSize) in [
                ("oci-layout", ContainerizationRuntimeAssetContract.initImageLayoutSHA256, ContainerizationRuntimeAssetContract.initImageLayoutSize),
                ("index.json", ContainerizationRuntimeAssetContract.initImageIndexJSONSHA256, ContainerizationRuntimeAssetContract.initImageIndexJSONSize)
            ] {
                let bytes = try readSafe(initRoot.appendingPathComponent(name))
                guard Int64(bytes.count) == expectedSize, digest(bytes) == expectedDigest else {
                    throw RuntimeQualificationCommandError.blocked("SDK init image layout binding mismatch")
                }
            }
            var parentMetadata = stat()
            guard lstat(root.deletingLastPathComponent().path, &parentMetadata) == 0,
                  parentMetadata.st_uid == geteuid(), parentMetadata.st_mode & 0o7777 == 0o700 else {
                throw RuntimeQualificationCommandError.blocked("SDK seed direct parent must be private and owned")
            }
            for image in options.images {
                guard try layoutDigest(image.layoutURL) == image.layoutDigest else {
                    throw RuntimeQualificationCommandError.blocked("SDK OCI tree digest mismatch")
                }
            }
            let executable = try SecureExecutableResolver.verify(path: "/usr/bin/pgrep", ownershipPolicy: .rootOnly)
            try validateProcessInventoryCode(processID: nil)
            let processes = try SecureSubprocessRunner().run(
                SecureSubprocessRequest(
                    executablePath: "/usr/bin/pgrep", arguments: ["-af", #"(^|/)hostwright-containerization-helper([[:space:]]|$)"#],
                    environment: SecureSubprocessEnvironment.minimal, workingDirectory: "/",
                    timeoutMilliseconds: 5_000, terminationGraceMilliseconds: 100,
                    maximumStandardOutputBytes: 2 * 1_024 * 1_024, maximumStandardErrorBytes: 64 * 1_024
                ),
                expectedExecutable: executable,
                suspendedProcessValidator: { try validateProcessInventoryCode(processID: $0) }
            )
            try validateHelperAbsence(processes)
            let staging = root.deletingLastPathComponent().appendingPathComponent(".sdk-seed-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: staging) }
            let images = staging.appendingPathComponent("images", isDirectory: true)
            try FileManager.default.createDirectory(at: images, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let store = try ImageStore(path: images)
            var imageReceipts: [[String: String]] = []
            for binding in options.images {
                imageReceipts.append(try await importImage(binding, into: store))
            }
            guard digest(try readSafe(options.config, privateFile: true)) == options.configDigest else {
                throw RuntimeQualificationCommandError.failed("SDK configuration changed during image staging")
            }
            if let set = options.imageSet, let pin = options.imageSetDigest {
                guard digest(try readSafe(set, maximumBytes: 64 * 1_024)) == pin else {
                    throw RuntimeQualificationCommandError.failed("SDK image set changed during staging")
                }
            }
            var report: [String: Any] = ["kind": "hostwright.sdk-seed.v1", "framework": ContainerizationRuntimeAssetContract.frameworkVersion,
                "frameworkRevision": ContainerizationRuntimeAssetContract.frameworkRevision, "dataRootPath": root.path,
                "configurationSHA256": options.configDigest]
            if let pin = options.imageSetDigest {
                report["kind"] = "hostwright.sdk-seed-set.v1"
                report["imageSetSHA256"] = pin
                report["images"] = imageReceipts
            } else {
                for (key, value) in imageReceipts[0] { report[key] = value }
            }
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            guard renamex_np(staging.path, root.path, UInt32(RENAME_EXCL)) == 0 else {
                throw RuntimeQualificationCommandError.failed("SDK data root appeared or could not be published")
            }
            return .success(String(decoding: data, as: UTF8.self) + "\n")
        } catch let error as RuntimeQualificationCommandError {
            return .failure(error.message, exitCode: error.exitCode)
        } catch { return .failure("SDK seed failed: \(error)", exitCode: 70) }
    }

    static func importImage(_ binding: ImageBinding, into store: ImageStore) async throws -> [String: String] {
        let imported = try await store.load(from: binding.layoutURL)
        guard imported.count == 1, let image = imported.first,
              image.reference == binding.reference,
              binding.descriptorDigest.map({ image.descriptor.digest == $0 }) ?? true,
              try await image.descriptor(for: .current).digest == binding.variantDigest,
              try layoutDigest(binding.layoutURL) == binding.layoutDigest else {
            throw RuntimeQualificationCommandError.failed("SDK imported image identity/input binding mismatch")
        }
        return ["OCITreeSHA256": binding.layoutDigest, "reference": image.reference,
                "descriptorDigest": image.descriptor.digest, "variantDigest": binding.variantDigest]
    }

    static func validateHelperAbsence(_ result: SecureSubprocessResult) throws {
        guard result.exitStatus == 1, result.terminationSignal == nil,
              !result.standardOutputTruncated, !result.standardErrorTruncated,
              result.standardOutput.isEmpty, result.standardError.isEmpty else {
            throw RuntimeQualificationCommandError.blocked("a Containerization helper is running or process inventory failed")
        }
    }

    private static func validateProcessInventoryCode(processID: pid_t?) throws {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(
            #"anchor apple and (identifier "com.apple.pkill" or identifier "com.apple.pgrep")"# as CFString, [], &requirement
        ) == errSecSuccess, let requirement else {
            throw RuntimeQualificationCommandError.blocked("system process inventory code requirement unavailable")
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate)
        let status: OSStatus
        if let processID {
            var code: SecCode?
            let attributes = [kSecGuestAttributePid as String: NSNumber(value: processID)] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
                throw RuntimeQualificationCommandError.blocked("system process inventory peer identity unavailable")
            }
            status = SecCodeCheckValidity(code, flags, requirement)
        } else {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: "/usr/bin/pgrep") as CFURL, [], &code) == errSecSuccess, let code else {
                throw RuntimeQualificationCommandError.blocked("system process inventory executable identity unavailable")
            }
            status = SecStaticCodeCheckValidity(code, flags, requirement)
        }
        guard status == errSecSuccess else {
            throw RuntimeQualificationCommandError.blocked("system process inventory code identity rejected")
        }
    }

    static func validDigest(_ value: String) -> Bool { value.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }
    static func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    static func overlap(_ lhs: URL, _ rhs: URL) -> Bool { lhs.path == rhs.path || lhs.path.hasPrefix(rhs.path + "/") || rhs.path.hasPrefix(lhs.path + "/") }

    static func safeAncestry(_ url: URL, allowMissingLeaf: Bool) throws {
        guard url.path.hasPrefix("/"), NSString(string: url.path).standardizingPath == url.path,
              !url.path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw RuntimeQualificationCommandError.blocked("unsafe SDK seed path") }
        var current = url
        var first = true
        while current.path != "/" {
            var info = stat()
            if lstat(current.path, &info) != 0 {
                guard first && allowMissingLeaf && errno == ENOENT else { throw RuntimeQualificationCommandError.blocked("missing/unsafe SDK seed ancestry") }
            } else {
                guard info.st_mode & S_IFMT != S_IFLNK,
                      info.st_uid == geteuid() || info.st_uid == 0,
                      info.st_mode & (S_IWGRP | S_IWOTH | S_ISUID | S_ISGID) == 0 else { throw RuntimeQualificationCommandError.blocked("untrusted SDK seed ancestry") }
            }
            first = false; current.deleteLastPathComponent()
        }
    }

    static func readSafe(_ url: URL, privateFile: Bool = false, maximumBytes: Int = 1_073_741_824) throws -> Data {
        try safeAncestry(url, allowMissingLeaf: false)
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw RuntimeQualificationCommandError.blocked("SDK bound file unavailable") }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= maximumBytes,
              !privateFile || (info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o600) else { throw RuntimeQualificationCommandError.blocked("unsafe SDK bound file") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let bytes = try handle.readToEnd() ?? Data()
        var after = stat()
        guard fstat(descriptor, &after) == 0, info.st_ino == after.st_ino, info.st_size == after.st_size,
              info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              bytes.count == Int(info.st_size) else { throw RuntimeQualificationCommandError.blocked("SDK bound file changed while reading") }
        return bytes
    }

    /// SHA256 of sorted UTF8 `relativePath + NUL + contentSHA256 + newline`.
    static func layoutDigest(_ root: URL) throws -> String {
        var enumerationFailed = false
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, errorHandler: { _, _ in enumerationFailed = true; return false }) else { throw RuntimeQualificationCommandError.blocked("OCI enumeration unavailable") }
        var files: [(String, String)] = []
        for case let url as URL in entries {
            try safeAncestry(url, allowMissingLeaf: false)
            var info = stat(); guard lstat(url.path, &info) == 0 else { throw RuntimeQualificationCommandError.blocked("OCI metadata unavailable") }
            if info.st_mode & S_IFMT == S_IFDIR { continue }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let hash = digest(try readSafe(url))
            if relative.hasPrefix("blobs/sha256/") && relative != "blobs/sha256/" + hash { throw RuntimeQualificationCommandError.blocked("OCI blob digest/name mismatch") }
            files.append((relative, hash))
        }
        guard !enumerationFailed, files.contains(where: { $0.0 == "oci-layout" }), files.contains(where: { $0.0 == "index.json" }), files.count <= 10_000 else { throw RuntimeQualificationCommandError.blocked("invalid OCI layout") }
        return digest(Data(files.sorted { $0.0 < $1.0 }.map { $0.0 + "\0" + $0.1 + "\n" }.joined().utf8))
    }
}
