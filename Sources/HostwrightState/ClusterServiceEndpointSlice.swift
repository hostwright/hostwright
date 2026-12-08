import Foundation

package struct ClusterServiceEndpointSlice: Codable, Equatable, Sendable {
    package struct Replica: Codable, Equatable, Sendable {
        package let nodeUUID: UUID
        package let placementID: String
        package let epoch: Int64

        package init(nodeUUID: UUID, placementID: String, epoch: Int64) {
            self.nodeUUID = nodeUUID
            self.placementID = placementID
            self.epoch = epoch
        }
    }

    package struct PortSpan: Codable, Equatable, Sendable {
        package let first: Int
        package let last: Int

        package init(_ range: ClosedRange<Int>) {
            first = range.lowerBound
            last = range.upperBound
        }
    }

    package struct Service: Codable, Equatable, Sendable {
        package let name: String
        package let ports: [PortSpan]
        package let replicas: [Replica]

        package init(name: String, ports: [PortSpan], replicas: [Replica]) {
            self.name = name
            self.ports = ports
            self.replicas = replicas
        }
    }

    package let projectUUID: UUID
    package let nodeUUID: UUID
    package let services: [Service]

    package init(projectUUID: UUID, nodeUUID: UUID, services: [Service]) {
        self.projectUUID = projectUUID
        self.nodeUUID = nodeUUID
        self.services = services
    }
}
