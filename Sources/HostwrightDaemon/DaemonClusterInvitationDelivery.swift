import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightControlTransport
import HostwrightCore
import HostwrightState

enum DaemonClusterInvitationDelivery {
  static func deliver(
    nodeName: String, address: String?, rejoin: Bool, expectedWorkerUUID: UUID?, authority: ClusterEnrollmentAuthority,
    input: OwnedInputDescriptor, peer: UnixPeerIdentity, deadline: ControlTransportDeadline
  ) throws {
    var issued: ClusterEnrollmentInvitation?
    do {
      try input.writeTerminal(
        peer: peer, maximumBytes: ClusterEnrollmentToken.maximumEncodedBytes + 1, deadline: deadline
      ) {
        let token = try authority.issue(nodeName: nodeName, address: address, rejoin: rejoin, expectedWorkerUUID: expectedWorkerUUID)
        issued = token.invitation
        return Data((try token.exportForOperator() + "\n").utf8)
      }
    } catch {
      if let issued {
        do { try authority.withdraw(issued) }
        catch {
          throw HostwrightDiagnostic(
            code: .partialFailure,
            message: "Terminal delivery failed and the invitation could not be withdrawn. Wait for it to expire before issuing another."
          )
        }
      }
      switch error {
      case ClusterEnrollmentError.invalidAddress:
        throw HostwrightDiagnostic(code: .commandUsage, message: ClusterEnrollmentError.invalidAddress.description)
      case let error as ClusterEnrollmentStateError:
        let code: HostwrightErrorCode
        switch error {
        case .controlUnavailable: code = .daemonDenied
        case .unavailableName, .reservationLimit, .unavailableInvitation: code = .daemonConflict
        case .invalidReservation: code = .commandUsage
        }
        throw HostwrightDiagnostic(code: code, message: error.description)
      case is StateStoreError:
        throw HostwrightDiagnostic(code: .stateStoreUnavailable, message: "Cluster invitation state is unavailable.")
      case is ClusterCertificateLifecycleError:
        throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Control certificate credentials are unavailable.")
      default:
        throw HostwrightDiagnostic(
          code: .daemonDenied,
          message: "Private terminal delivery of the worker invitation failed."
        )
      }
    }
  }
}
