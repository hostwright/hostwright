import Darwin
import Foundation
import HostwrightCore

public struct ContainerizationHelperClientConfiguration: Equatable, Sendable {
    public static let socketName = "containerization-helper.sock"

    public let executableURL: URL
    public let configurationURL: URL
    public let runtimeDirectoryURL: URL
    public let socketURL: URL
    public let launchTimeoutMilliseconds: Int64
    public let requestTimeoutMilliseconds: Int64

    public init(
        executableURL: URL,
        configurationURL: URL,
        runtimeDirectoryURL: URL,
        launchTimeoutMilliseconds: Int64 = 5_000,
        requestTimeoutMilliseconds: Int64 = 30_000
    ) throws {
        guard launchTimeoutMilliseconds > 0, requestTimeoutMilliseconds > 0 else {
            throw ContainerizationHelperClientError.invalidResponse
        }
        try Self.requireNormalizedAbsolute(executableURL)
        try Self.requireNormalizedAbsolute(configurationURL)
        try Self.requireNormalizedAbsolute(runtimeDirectoryURL)
        let socketURL = runtimeDirectoryURL.appendingPathComponent(Self.socketName, isDirectory: false)
        try Self.requireNormalizedAbsolute(socketURL)
        guard socketURL.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw ContainerizationHelperClientError.pathNotNormalized
        }
        self.executableURL = executableURL
        self.configurationURL = configurationURL
        self.runtimeDirectoryURL = runtimeDirectoryURL
        self.socketURL = socketURL
        self.launchTimeoutMilliseconds = launchTimeoutMilliseconds
        self.requestTimeoutMilliseconds = requestTimeoutMilliseconds
    }

    public static func installed(
        hostExecutableURL: URL? = Bundle.main.executableURL,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ContainerizationHelperClientConfiguration {
        guard let hostExecutableURL else {
            throw ContainerizationHelperClientError.unsafeExecutable
        }
        let helper = hostExecutableURL
            .deletingLastPathComponent()
            .appendingPathComponent("hostwright-containerization-helper", isDirectory: false)
        let paths = try HostwrightLocalPathResolver.resolve(
            homeDirectory: homeDirectoryURL.path,
            environment: environment
        ).layout
        return try ContainerizationHelperClientConfiguration(
            executableURL: helper,
            configurationURL: URL(fileURLWithPath: paths.configurationDirectory, isDirectory: true)
                .appendingPathComponent("containerization-helper.json", isDirectory: false),
            runtimeDirectoryURL: URL(fileURLWithPath: paths.runtimeDirectory, isDirectory: true)
                .appendingPathComponent("helper", isDirectory: true)
        )
    }

    public func validateForLaunch(expectedUserID: uid_t = geteuid()) throws {
        try Self.requirePrivateFile(
            executableURL,
            owner: expectedUserID,
            allowRootOwner: true,
            executable: true,
            error: .unsafeExecutable
        )
        try Self.requirePrivateFile(
            configurationURL,
            owner: expectedUserID,
            allowRootOwner: false,
            executable: false,
            error: .unsafeConfiguration
        )

        var runtimeMetadata = stat()
        if lstat(runtimeDirectoryURL.path, &runtimeMetadata) == 0 {
            guard (runtimeMetadata.st_mode & S_IFMT) == S_IFDIR,
                  runtimeMetadata.st_uid == expectedUserID,
                  runtimeMetadata.st_mode & 0o7777 == 0o700 else {
                throw ContainerizationHelperClientError.unsafeRuntimeDirectory
            }
        } else {
            guard errno == ENOENT else {
                throw ContainerizationHelperClientError.unsafeRuntimeDirectory
            }
            var parentMetadata = stat()
            let parent = runtimeDirectoryURL.deletingLastPathComponent()
            guard lstat(parent.path, &parentMetadata) == 0,
                  (parentMetadata.st_mode & S_IFMT) == S_IFDIR,
                  parentMetadata.st_uid == expectedUserID,
                  parentMetadata.st_mode & (S_IWGRP | S_IWOTH | S_ISUID | S_ISGID) == 0 else {
                throw ContainerizationHelperClientError.unsafeRuntimeDirectory
            }
        }
    }

    private static func requireNormalizedAbsolute(_ url: URL) throws {
        guard url.path.hasPrefix("/"),
              !url.path.contains("\0") else {
            throw ContainerizationHelperClientError.pathNotAbsolute
        }
        let normalized = NSString(string: url.path).standardizingPath
        guard normalized == url.path,
              url.path.utf8.count <= 1_024,
              url.path.unicodeScalars.allSatisfy({ scalar in
                  scalar.value >= 0x20 && scalar.value != 0x7f
              }) else {
            throw ContainerizationHelperClientError.pathNotNormalized
        }
    }

    private static func requirePrivateFile(
        _ url: URL,
        owner: uid_t,
        allowRootOwner: Bool,
        executable: Bool,
        error: ContainerizationHelperClientError
    ) throws {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              (metadata.st_uid == owner || (allowRootOwner && metadata.st_uid == 0)),
              metadata.st_nlink == 1,
              metadata.st_mode & (S_IWGRP | S_IWOTH | S_ISUID | S_ISGID | S_ISTXT) == 0,
              !executable || metadata.st_mode & S_IXUSR != 0 else {
            throw error
        }
    }
}
