import Foundation

public enum ControlAuthenticationWireContract {
  public static let challengeAllowedKeys: Set<String> = [
    "apiVersion", "protocolRevision", "kind", "credentialProofRequired", "protocolLabel",
    "subjectID", "serverNonce", "daemonGeneration", "socketDevice", "socketInode", "peerUID",
    "peerGID", "peerPID", "peerPIDVersion", "peerAuditSessionID", "codeDirectoryHash",
  ]
  public static let responseAllowedKeys: Set<String> = [
    "apiVersion", "protocolRevision", "kind", "credentialID", "signatureDERBase64",
  ]

  public static func decodeChallenge(_ data: Data) throws -> ControlPeerCredentialChallenge {
    let value = try Phase09StrictDecoder.decode(
      ControlPeerCredentialChallenge.self,
      from: data,
      allowedKeys: challengeAllowedKeys,
      requiredKeys: challengeAllowedKeys
    )
    try value.validate()
    return value
  }

  public static func decodeResponse(
    _ data: Data,
    for challenge: ControlPeerCredentialChallenge
  ) throws -> ControlAuthenticationResponse {
    let required: Set<String> = ["apiVersion", "protocolRevision", "kind"]
    let value = try Phase09StrictDecoder.decode(
      ControlAuthenticationResponse.self,
      from: data,
      allowedKeys: responseAllowedKeys,
      requiredKeys: required
    )
    try value.validate(for: challenge)
    return value
  }
}
