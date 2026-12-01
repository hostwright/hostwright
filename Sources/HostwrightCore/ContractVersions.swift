public enum HostwrightContractVersions {
    public static let manifest = 3
    public static let controlAPI = 2
    public static let controlAPIRevision = "2.3"
    public static let clusterProtocol = 1
    public static let runtimeProviderAPI = 2
    public static let storageProviderAPI = 1
    public static let networkProviderSPI = 1
    public static let pluginABI = 1
    public static let stateSchema = 28
}

public struct HostwrightContractSnapshot: Codable, Equatable, Sendable {
    public let manifest: Int
    public let controlAPI: Int
    public let runtimeProviderAPI: Int
    public let storageProviderAPI: Int
    public let networkProviderSPI: Int
    public let pluginABI: Int
    public let stateSchema: Int
    public let controlAPIRevision: String?
    public let clusterProtocol: Int?

    public init(
        manifest: Int = HostwrightContractVersions.manifest,
        controlAPI: Int = HostwrightContractVersions.controlAPI,
        runtimeProviderAPI: Int = HostwrightContractVersions.runtimeProviderAPI,
        storageProviderAPI: Int =
            HostwrightContractVersions.storageProviderAPI,
        networkProviderSPI: Int =
            HostwrightContractVersions.networkProviderSPI,
        pluginABI: Int = HostwrightContractVersions.pluginABI,
        stateSchema: Int = HostwrightContractVersions.stateSchema,
        controlAPIRevision: String? = HostwrightContractVersions.controlAPIRevision,
        clusterProtocol: Int? = HostwrightContractVersions.clusterProtocol
    ) {
        self.manifest = manifest
        self.controlAPI = controlAPI
        self.runtimeProviderAPI = runtimeProviderAPI
        self.storageProviderAPI = storageProviderAPI
        self.networkProviderSPI = networkProviderSPI
        self.pluginABI = pluginABI
        self.stateSchema = stateSchema
        self.controlAPIRevision = controlAPIRevision
        self.clusterProtocol = clusterProtocol
    }
}
