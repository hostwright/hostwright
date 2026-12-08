import Darwin

extension NetworkHelperClient {
    package func connectedProcessID() throws -> pid_t {
        let descriptor = try connect(to: nil)
        defer { Darwin.close(descriptor) }
        return try NetworkHelperPeerSecurity.validateSameUser(connectionDescriptor: descriptor)
    }
}
