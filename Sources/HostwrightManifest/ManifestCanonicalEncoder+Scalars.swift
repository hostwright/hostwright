import Foundation

extension ManifestCanonicalEncoder {
    static func appendArray(_ values: [String], key: String, indent: Int, to lines: inout [String]) {
        guard !values.isEmpty else { return }
        lines.append("\(String(repeating: " ", count: indent))\(key): \(array(values))")
    }

    static func array(_ values: [String]) -> String {
        "[" + values.map(quote).joined(separator: ", ") + "]"
    }

    static func quote(_ value: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes])
        let encoded = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(encoded.dropFirst().dropLast())
    }
}
