import Foundation

/// A JSON value with deterministic serialisation (object keys are sorted), so
/// that serialised PIF objects can double as their own content signatures.
public enum JSON: Sendable, Hashable, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
  ExpressibleByDictionaryLiteral, ExpressibleByBooleanLiteral
{
  case string(String)
  case array([JSON])
  case object([String: JSON])
  case bool(Bool)
  case null

  public init(stringLiteral value: String) { self = .string(value) }
  public init(arrayLiteral elements: JSON...) { self = .array(elements) }
  public init(dictionaryLiteral elements: (String, JSON)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
  }
  public init(booleanLiteral value: Bool) { self = .bool(value) }

  /// PIF encodes booleans as the strings `"true"`/`"false"`.
  public static func pifBool(_ value: Bool) -> JSON { .string(value ? "true" : "false") }

  public func serialized(pretty: Bool = false) -> String {
    var output = ""
    write(to: &output, pretty: pretty, indent: 0)
    return output
  }

  private func write(to output: inout String, pretty: Bool, indent: Int) {
    let newline = pretty ? "\n" : ""
    let padding = pretty ? String(repeating: "  ", count: indent + 1) : ""
    let closingPadding = pretty ? String(repeating: "  ", count: indent) : ""
    switch self {
      case .string(let value):
        Self.writeString(value, to: &output)
      case .bool(let value):
        output += value ? "true" : "false"
      case .null:
        output += "null"
      case .array(let values):
        guard !values.isEmpty else { output += "[]"; return }
        output += "[" + newline
        for (index, value) in values.enumerated() {
          output += padding
          value.write(to: &output, pretty: pretty, indent: indent + 1)
          output += (index == values.count - 1 ? "" : ",") + newline
        }
        output += closingPadding + "]"
      case .object(let members):
        guard !members.isEmpty else { output += "{}"; return }
        output += "{" + newline
        let keys = members.keys.sorted()
        for (index, key) in keys.enumerated() {
          output += padding
          Self.writeString(key, to: &output)
          output += pretty ? ": " : ":"
          members[key]!.write(to: &output, pretty: pretty, indent: indent + 1)
          output += (index == keys.count - 1 ? "" : ",") + newline
        }
        output += closingPadding + "}"
    }
  }

  private static func writeString(_ value: String, to output: inout String) {
    output += "\""
    for scalar in value.unicodeScalars {
      switch scalar {
        case "\"": output += "\\\""
        case "\\": output += "\\\\"
        case "\n": output += "\\n"
        case "\r": output += "\\r"
        case "\t": output += "\\t"
        case let scalar where scalar.value < 0x20:
          output += String(format: "\\u%04x", scalar.value)
        default:
          output.unicodeScalars.append(scalar)
      }
    }
    output += "\""
  }

  /// A short, stable content hash (64-bit FNV-1a, hex) used for PIF object
  /// signatures. swift-build only needs signatures to change when content does.
  public var contentHash: String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in serialized().utf8 {
      hash ^= UInt64(byte)
      hash &*= 0x0000_0100_0000_01b3
    }
    return String(hash, radix: 16)
  }
}
