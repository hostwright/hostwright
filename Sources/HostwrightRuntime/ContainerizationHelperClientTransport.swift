import Darwin
import Foundation

public struct ContainerizationHelperTransportResponse: Equatable, Sendable {
    public let frame: Data
    public let peerProcessID: pid_t
    public let socketDevice: UInt64
    public let socketInode: UInt64

    public init(
        frame: Data,
        peerProcessID: pid_t,
        socketDevice: UInt64 = 0,
        socketInode: UInt64 = 0
    ) {
        self.frame = frame
        self.peerProcessID = peerProcessID
        self.socketDevice = socketDevice
        self.socketInode = socketInode
    }
}

public struct ContainerizationHelperClientTransport: Sendable {
    private let exchangeImplementation: @Sendable (
        Data,
        URL,
        Int64,
        pid_t?
    ) async throws -> ContainerizationHelperTransportResponse

    public init(
        exchange: @escaping @Sendable (
            _ frame: Data,
            _ socketURL: URL,
            _ deadlineUnixMilliseconds: Int64,
            _ expectedProcessID: pid_t?
        ) async throws -> ContainerizationHelperTransportResponse
    ) {
        self.exchangeImplementation = exchange
    }

    public func exchange(
        frame: Data,
        socketURL: URL,
        deadlineUnixMilliseconds: Int64,
        expectedProcessID: pid_t?
    ) async throws -> ContainerizationHelperTransportResponse {
        try await exchangeImplementation(
            frame,
            socketURL,
            deadlineUnixMilliseconds,
            expectedProcessID
        )
    }

    public static let unix = ContainerizationHelperClientTransport { frame, socketURL, deadline, expectedPID in
        try ContainerizationHelperUnixClient.exchange(
            frame: frame,
            socketURL: socketURL,
            deadlineUnixMilliseconds: deadline,
            expectedProcessID: expectedPID
        )
    }
}
