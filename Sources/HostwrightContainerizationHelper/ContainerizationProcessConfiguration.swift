import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Foundation

extension ContainerizationHelperPersistedRecord {
    func configure(
        _ configuration: inout LinuxContainer.Configuration,
        resources: LinuxContainer.Configuration,
        writer: any Writer,
        guestPolicyShare: URL?
    ) {
        for mount in self.volumeMounts ?? [] {
            let flags = ["nodev", "nosuid"] + (mount.access == .readOnly ? ["ro"] : [])
            configuration.mounts.append(.share(source: mount.source, destination: mount.target, options: flags))
        }
        configuration.cpus = resources.cpus
        configuration.memoryInBytes = resources.memoryInBytes
        configuration.process.environmentVariables = self.environment.map { "\($0.name)=\($0.value)" }
        if let guestPolicyShare {
            configuration.mounts.append(
                .share(
                    source: guestPolicyShare.path,
                    destination:
                        ContainerizationGuestPolicyAsset
                        .guestDirectoryPath,
                    options: ["ro", "nodev", "nosuid"]
                )
            )
            configuration.process.arguments = [
                ContainerizationGuestPolicyAsset.guestLoaderPath,
                "--bootstrap",
                ContainerizationGuestPolicyAsset
                    .guestBootstrapRequestPath,
                "--"
            ] + self.command
            configuration.process.workingDirectory = "/"
            configuration.process.user = User(uid: 0, gid: 0)
            configuration.process.noNewPrivileges = false
            configuration.process.capabilities = LinuxCapabilities(
                capabilities: [
                    .netAdmin,
                    .setgid,
                    .setpcap,
                    .setuid
                ]
            )
        } else {
            configuration.process.arguments = self.command
            configuration.process.workingDirectory =
                self.workingDirectory ?? "/"
            if let user = self.user {
                configuration.process.user = User(username: user)
            }
        }
        configuration.process.stdout = writer
        configuration.process.stderr = writer
    }
}
