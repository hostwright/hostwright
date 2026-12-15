import Foundation

/// Confine formatter state to one pass through a database snapshot or export.
/// Retain the legacy whole-second format alongside the current millisecond format.
struct AuditTimestampCodec {
  private let fractional = ISO8601DateFormatter()
  private let whole = ISO8601DateFormatter()

  init() {
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  }

  func encode(_ timestamp: Date) -> String {
    fractional.string(from: timestamp)
  }

  func parse(_ value: String) -> Date? {
    fractional.date(from: value) ?? whole.date(from: value)
  }
}
