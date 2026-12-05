import HostwrightCLI
import HostwrightCluster
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightControlSecurity
import HostwrightControlTransport
import HostwrightCore

extension HostwrightDaemonControlService {
  static func unaryInputEnvironment(
    for command: CLICommand, input: OwnedInputDescriptor?, deadline: ControlTransportDeadline,
    environment: CLIEnvironment, peer: UnixPeerIdentity? = nil,
    enrollmentAuthority: ClusterEnrollmentAuthority? = nil,
    workerEnrollment: DaemonClusterEnrollment.Worker? = nil
  ) throws -> CLIEnvironment {
    guard CLIControlCommandExecutor.requiresUnaryInput(command) == (input != nil) else {
      throw HostwrightDiagnostic(code: .controlAPIInvalid, message: "The CLI command requires its exact protected input channel.")
    }
    guard let input else { return environment }
    if case .nodeAdd = command {
      guard let peer else { throw PersistentControlServerError.invalidRequest }
      try input.bindConsumer("node.add")
      var scoped = environment
      if let enrollmentAuthority {
        scoped.issueClusterInvitation = { name, address, rejoin, worker in
          try DaemonClusterInvitationDelivery.deliver(
            nodeName: name, address: address, rejoin: rejoin, expectedWorkerUUID: worker,
            authority: enrollmentAuthority, input: input, peer: peer, deadline: deadline
          )
        }
      } else {
        scoped.issueClusterInvitation = nil
      }
      return scoped
    }
    if case .nodeJoin = command {
      try input.bindConsumer("node.join")
      var scoped = environment
      scoped.joinClusterWorker = nil
      if let workerEnrollment {
        scoped.readSecretInput = {
          do { return try input.read(maximumBytes: ClusterEnrollmentToken.maximumEncodedBytes, deadline: deadline) }
          catch ControlUnaryInputError.tooLarge {
            throw HostwrightDiagnostic(code: .secretInvalid, message: "The worker invitation exceeds 4 KiB.")
          }
        }
        scoped.joinClusterWorker = { invitation, rejoin in
          try await workerEnrollment.join(invitation: invitation, rejoin: rejoin, deadline: deadline)
        }
      }
      return scoped
    }
    let identity: String
    switch command {
    case .secret(let options):
      switch options.action {
      case .create(let reference): identity = "secret.create:" + reference.rawValue
      case .update(let reference): identity = "secret.update:" + reference.rawValue
      default: throw PersistentControlServerError.invalidRequest
      }
    case .registry(let options):
      guard case .login(let server, let username) = options.action else { throw PersistentControlServerError.invalidRequest }
      identity = "registry.login:" + server + "\n" + username
    default: throw PersistentControlServerError.invalidRequest
    }
    try input.bindConsumer(identity)
    var scoped = environment
    let registry: Bool
    if case .registry = command { registry = true } else { registry = false }
    scoped.readSecretInput = {
      do { return try input.read(maximumBytes: 65_536, deadline: deadline) }
      catch ControlUnaryInputError.tooLarge {
        throw HostwrightDiagnostic(code: registry ? .registryInvalid : .secretInvalid,
          message: "Secret values must not exceed 64 KiB.")
      } catch is CancellationError {
        throw HostwrightDiagnostic(code: registry ? .registryCancelled : .secretCancelled,
          message: "Secret input was cancelled.")
      }
    }
    return scoped
  }
}
