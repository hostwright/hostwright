import HostwrightRuntime

struct ImageLifecycleInput: Codable, Equatable, Sendable {
    let operation: RuntimeImageLifecycleOperation
    let sourceReferences: [String]
    let targetReference: String?
    let contextPath: String?
    let dockerfilePath: String?
    let archivePath: String?
    let platform: String?
    let offline: Bool
    let noCache: Bool
    let exactPruneReferences: [String]?
    let expectedAbsentPruneReferences: [String]?
    let confirmedCachePlanSHA256: String?
    let expectedProviderID: RuntimeProviderID?
    let expectedCapabilitySHA256: String?

    init(
        operation: RuntimeImageLifecycleOperation,
        sourceReferences: [String] = [],
        targetReference: String? = nil,
        contextPath: String? = nil,
        dockerfilePath: String? = nil,
        archivePath: String? = nil,
        platform: String? = nil,
        offline: Bool = false,
        noCache: Bool = false,
        exactPruneReferences: [String]? = nil,
        expectedAbsentPruneReferences: [String]? = nil,
        confirmedCachePlanSHA256: String? = nil,
        expectedProviderID: RuntimeProviderID? = nil,
        expectedCapabilitySHA256: String? = nil
    ) {
        self.operation = operation
        self.sourceReferences = sourceReferences
        self.targetReference = targetReference
        self.contextPath = contextPath
        self.dockerfilePath = dockerfilePath
        self.archivePath = archivePath
        self.platform = platform
        self.offline = offline
        self.noCache = noCache
        self.exactPruneReferences =
            exactPruneReferences.map { Array(Set($0)).sorted() }
        self.expectedAbsentPruneReferences =
            expectedAbsentPruneReferences.map {
                Array(Set($0)).sorted()
            }
        self.confirmedCachePlanSHA256 = confirmedCachePlanSHA256
        self.expectedProviderID = expectedProviderID
        self.expectedCapabilitySHA256 =
            expectedCapabilitySHA256
    }
}

struct ImageLifecycleExecution: Sendable {
    let providerID: RuntimeProviderID
    let result: RuntimeImageOperationResult
    let createdReferences: [String]
    let deletedReferences: [String]
    let progress: [RuntimeImageProgressEvent]
}
