import HostwrightControlPlane

public struct PersistentControlPreparedRequest: @unchecked Sendable {
  public typealias Execution = @Sendable (
    ControlRequestEnvelope, ControlTransportDeadline
  ) throws -> ControlResponseEnvelope

  public let request: ControlRequestEnvelope
  let execution: Execution?
  let cleanup: @Sendable () -> Void
  let retainsTerminalResponse: Bool

  public init(
    request: ControlRequestEnvelope,
    retainsTerminalResponse: Bool = true,
    execution: Execution? = nil,
    cleanup: @escaping @Sendable () -> Void = {}
  ) throws {
    try request.validate()
    self.request = request
    self.retainsTerminalResponse = retainsTerminalResponse
    self.execution = execution
    self.cleanup = cleanup
  }
}
