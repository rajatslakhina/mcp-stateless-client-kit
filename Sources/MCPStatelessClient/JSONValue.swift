import Foundation

/// A dynamic JSON value.
///
/// MCP's `_meta`, tool arguments, tool results and extension capability maps are all
/// open-world JSON — the client cannot have a static Swift type for them. That forces a
/// dynamic representation, and a dynamic representation decoded from a remote peer is an
/// attack surface: the natural recursive `Decodable` conformance will recurse once per
/// nesting level, so a body of ten thousand `[` characters overflows the stack and
/// terminates the process before any of our validation code ever runs.
///
/// So decoding is depth-limited. `Decoder.codingPath.count` is the current nesting depth,
/// which lets the limit be enforced without threading state through the recursion.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    /// Integers are kept distinct from doubles so that a 64-bit id round-trips exactly.
    /// Collapsing everything to `Double` silently corrupts ids above 2^53.
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// Maximum nesting depth accepted when decoding. Chosen well above any legitimate MCP
    /// payload and well below the stack depth at which recursive decoding faults.
    public static let maximumDecodingDepth = 64
}

extension JSONValue: Codable {
    public init(from decoder: any Decoder) throws {
        guard decoder.codingPath.count <= JSONValue.maximumDecodingDepth else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "JSON nesting exceeded \(JSONValue.maximumDecodingDepth) levels")
            )
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Unsupported JSON value")
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

public extension JSONValue {
    /// Non-trapping member lookup. Returns `nil` rather than crashing for every
    /// wrong-shape case, because the shape is chosen by the remote peer, not by us.
    subscript(key: String) -> JSONValue? {
        guard case .object(let members) = self else { return nil }
        return members[key]
    }

    /// Non-trapping index lookup — bounds-checked, so a short array from the server
    /// cannot become an out-of-range crash.
    subscript(index: Int) -> JSONValue? {
        guard case .array(let elements) = self, index >= 0, index < elements.count else { return nil }
        return elements[index]
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        // A JSON number may legitimately arrive as `3.0`. Accept it only when it is
        // exactly integral and inside `Int`'s range — `Int(exactly:)` returns nil for
        // NaN, infinity, out-of-range and fractional values instead of trapping or
        // rounding. An earlier version rounded first, so `2.9` was silently accepted as
        // `3`: a server sending a fractional sequence number or TTL got a plausible wrong
        // value rather than a rejection.
        case .double(let value): return Int(exactly: value)
        default: return nil
        }
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let members) = self { return members }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let elements) = self { return elements }
        return nil
    }
}
