import CryptoKit
import Foundation
import HostwrightCommandTransport
import HostwrightControlPlane

enum DaemonControlOperationClassification {
    static let mutatingOperations = Set([
      "up", "down", "run", "start", "stop", "restart", "rm", "update",
      "image", "registry", "volume",
      "audit.export",
      "rbac.role.create", "rbac.role.update", "rbac.role.delete",
      "rbac.binding.create", "rbac.binding.delete",
      "rbac.delegation.create", "rbac.delegation.revoke",
      "admission.policy.create", "admission.policy.set-enabled",
      "admission.policy.delete", "admission.exception.create",
      "admission.exception.delete",
    ]).union(WorkloadProfileControlOperations.mutatingOperations)
      .union(PluginControlOperations.mutatingOperations)
      .union(SchedulerControlOperations.mutatingOperations)

    static func isMutation(_ request: ControlRequestEnvelope) throws -> Bool {
      if SchedulerControlOperations.isReadOnly(operation: request.operation) {
        return false
      }
      if try CLIControlRoute.validateStreamPreparation(request: request) != nil {
        return false
      }
      if let route = try CLIControlRoute.validate(request: request) {
        return route.mutating
      }
      return mutatingOperations.contains(request.operation)
    }
}

extension HostwrightDaemonControlService {
  static func lifecycleOperationIdentity(
    subjectID: String, request: ControlRequestEnvelope
  ) throws -> String {
    let identity = try ControlPlaneCanonicalJSON.encode([
      subjectID, request.operation,
      request.idempotencyKey == nil ? "request-id" : "idempotency-key",
      request.idempotencyKey ?? request.requestID
    ])
    return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
  }
}
