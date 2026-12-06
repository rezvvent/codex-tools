import Foundation

package enum JSON: Codable, Equatable, Sendable {
    case object([String: JSON])
    case array([JSON])
    case string(String)
    case integer(Int64)
    case number(Double)
    case bool(Bool)
    case null

    package init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let value = try? value.decode(Bool.self) { self = .bool(value) }
        else if let value = try? value.decode(Int64.self) { self = .integer(value) }
        else if let value = try? value.decode(Double.self) { self = .number(value) }
        else if let value = try? value.decode(String.self) { self = .string(value) }
        else if let value = try? value.decode([JSON].self) { self = .array(value) }
        else { self = .object(try value.decode([String: JSON].self)) }
    }

    package func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let content): try value.encode(content)
        case .integer(let content): try value.encode(content)
        case .number(let content): try value.encode(content)
        case .string(let content): try value.encode(content)
        case .array(let content): try value.encode(content)
        case .object(let content): try value.encode(content)
        }
    }

    package var object: [String: JSON]? { if case .object(let value) = self { value } else { nil } }
    package var array: [JSON]? { if case .array(let value) = self { value } else { nil } }
    package var string: String? { if case .string(let value) = self { value } else { nil } }
    package var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    package var int: Int? { if case .integer(let value) = self { Int(exactly: value) } else { nil } }
    package var double: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .number(let value): value
        default: nil
        }
    }

    package subscript(_ name: String) -> JSON { object?[name] ?? .null }

    package static func encode<T: Encodable>(_ value: T) throws -> JSON {
        try Codec.decoder().decode(JSON.self, from: Codec.encoder().encode(value))
    }

    package func decoded<T: Decodable>(_ type: T.Type) throws -> T {
        try Codec.decoder().decode(type, from: Codec.encoder().encode(self))
    }
}

package enum Codec {
    package static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    package static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

package enum Failure: String, Error, Codable, Sendable, LocalizedError {
    case invalidInput, notFound, conflict, unavailable, incompatible, authentication, forbidden
    case timeout, transport, keychain, integrity, busy, unsafeResume, quotaBlocked, cancelled, unsupported

    package var exitCode: Int32 {
        switch self {
        case .invalidInput: 2
        case .notFound: 3
        case .conflict: 4
        case .unavailable: 5
        case .incompatible: 6
        case .authentication: 7
        case .forbidden: 8
        case .timeout: 9
        case .transport: 10
        case .keychain: 11
        case .integrity: 12
        case .busy: 13
        case .unsafeResume: 14
        case .quotaBlocked: 15
        case .cancelled: 16
        case .unsupported: 17
        }
    }

    package var errorDescription: String? {
        switch self {
        case .invalidInput: "Check the entered values and try again."
        case .notFound: "The selected item could not be found."
        case .conflict: "The selection or data changed. Refresh and try again."
        case .unavailable: "The service is temporarily unavailable."
        case .incompatible: "The selected Codex binary does not implement the required App Server contract."
        case .authentication: "Sign in to the selected profile and confirm the account."
        case .forbidden: "The requested operation is not allowed in this profile or workspace."
        case .timeout: "The operation reached its timeout."
        case .transport: "The connection closed or returned an invalid response."
        case .keychain: "Unlock your macOS Keychain and retry."
        case .integrity: "The workspace storage or runtime isolation could not be verified."
        case .busy: "Another operation is using this profile or project."
        case .unsafeResume: "Inspect the chat and project changes before starting another turn."
        case .quotaBlocked: "Wait for the original profile’s quota recovery to be confirmed."
        case .cancelled: "The operation was cancelled."
        case .unsupported: "This operation is unavailable in the selected configuration."
        }
    }
}
