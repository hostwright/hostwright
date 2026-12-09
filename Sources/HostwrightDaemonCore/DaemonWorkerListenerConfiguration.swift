import Foundation
import HostwrightCluster

public struct DaemonWorkerListenerConfiguration: Codable, Equatable, Sendable {
    public let interface: String
    public let address: String
    public let port: UInt16
    public let allowedPeerCIDRs: [String]
    public let clusterSecretDeliveryEnabled: Bool?

    public init(interface: String, address: String, port: UInt16, allowedPeerCIDRs: [String],
                clusterSecretDeliveryEnabled: Bool = false) throws {
        let policy = try ClusterNodeListenerPolicy(interface: interface, address: address, port: port, allowedPeerCIDRs: allowedPeerCIDRs)
        self.interface = policy.interface
        self.address = policy.address
        self.port = policy.port
        self.allowedPeerCIDRs = policy.allowedPeerCIDRs
        self.clusterSecretDeliveryEnabled = clusterSecretDeliveryEnabled ? true : nil
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(interface: values.decode(String.self, forKey: .interface), address: values.decode(String.self, forKey: .address),
                      port: values.decode(UInt16.self, forKey: .port), allowedPeerCIDRs: values.decode([String].self, forKey: .allowedPeerCIDRs),
                      clusterSecretDeliveryEnabled: values.decodeIfPresent(Bool.self, forKey: .clusterSecretDeliveryEnabled) ?? false)
    }

    var daemonArguments: [String] {
        ["--role", DaemonRole.worker.rawValue, "--cluster-bind-interface", interface,
         "--cluster-bind-address", address, "--cluster-bind-port", String(port)]
            + allowedPeerCIDRs.flatMap { ["--cluster-allow-peer", $0] }
            + (clusterSecretDeliveryEnabled == true ? ["--cluster-secret-delivery"] : [])
    }
}
