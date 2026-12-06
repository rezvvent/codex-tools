import Domain
import Foundation

package enum FileIntegration: String, Codable, Sendable {
    case codex, openCode, claude

    package var filenames: [String] {
        switch self {
        case .codex: ["config.toml"]
        case .openCode: ["opencode.json"]
        case .claude: ["settings.json", "settings.local.json"]
        }
    }
}

package struct ConfigurationPatch: Sendable {
    package struct Receipt: Codable, Sendable {
        package let file: String
        package let integration: FileIntegration
        fileprivate let insertion: Data

        package func revert() throws {
            let path = URL(fileURLWithPath: file)
            guard integration.filenames.contains(path.lastPathComponent) else { throw Failure.integrity }
            let current = try SecureFiles.read(path, maxBytes: Self.limit)
            guard let match = current.range(of: insertion), current[match.upperBound...].range(of: insertion) == nil else {
                throw Failure.conflict
            }
            var restored = current
            restored.removeSubrange(match)
            if integration != .codex { _ = try ConfigurationPatch.json(restored) }
            try SecureFiles.writeAtomically(restored, to: path, replacing: current)
        }

        fileprivate static let limit = 1_048_576
    }

    package let receipt: Receipt
    private let original: Data
    private let updated: Data

    package var preview: String {
        String(decoding: receipt.insertion, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
            .map { "+ " + $0 }.joined(separator: "\n")
    }

    package init(integration: FileIntegration, path: URL, port: Int, model: String) throws {
        guard integration.filenames.contains(path.lastPathComponent), let canonical = SecureFiles.canonicalPath(path.path),
              canonical == path.path, (1...65535).contains(port), ModelRoute.validName(model) else { throw Failure.invalidInput }
        let original = try SecureFiles.read(path, maxBytes: Receipt.limit)
        let origin = "http://127.0.0.1:" + String(port)
        let insertion: Data
        let offset: Int
        switch integration {
        case .codex:
            guard let source = String(data: original, encoding: .utf8), !source.localizedCaseInsensitiveContains("switchboard"),
                  !source.contains("[model_providers]") else { throw Failure.conflict }
            // The new table has a distinct name. Keep the existing default model/provider untouched.
            let line = source.contains("\r\n") ? "\r\n" : "\n"
            let lines = ["", "", "# codex-switchboard begin", "[model_providers.switchboard]", "name = \"Codex Switchboard\"",
                         "base_url = \"\(origin)/v1\"", "wire_api = \"responses\"", "env_key = \"SWITCHBOARD_API_KEY\"",
                         "# codex-switchboard end", ""]
            insertion = Data(lines.joined(separator: line).utf8)
            offset = original.count
        case .openCode:
            let root = try Self.json(original)
            let providers = root["provider"]
            guard providers == nil || providers?.object != nil, providers?.object?["switchboard"] == nil else {
                throw Failure.conflict
            }
            let provider: JSON = .object([
                "npm": .string("@ai-sdk/openai-compatible"),
                "name": .string("Codex Switchboard"),
                "options": .object(["baseURL": .string(origin + "/v1"), "apiKey": .string("{env:SWITCHBOARD_API_KEY}")]),
                "models": .object([model: .object(["name": .string(model)])])
            ])
            let member: (String, JSON) = providers == nil ? ("provider", .object(["switchboard": provider])) : ("switchboard", provider)
            (offset, insertion) = try Self.insert(member, into: original, at: providers == nil ? nil : "provider",
                                                  hasMembers: providers?.object?.isEmpty == false || providers == nil && !root.isEmpty)
        case .claude:
            let root = try Self.json(original)
            let env = root["env"]
            guard env == nil || env?.object != nil,
                  ["ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"].allSatisfy({
                      env?.object?[$0] == nil
                  }) else { throw Failure.conflict }
            let additions = ["ANTHROPIC_BASE_URL": JSON.string(origin), "ANTHROPIC_MODEL": .string(model)]
            if let env, let fields = env.object {
                let position = try Self.objectOffset(in: original, key: "env")
                let base = String(decoding: try Codec.encoder().encode(additions), as: UTF8.self)
                offset = position
                insertion = Self.fragment(String(base.dropFirst().dropLast()), hasMembers: !fields.isEmpty, context: original)
            } else {
                (offset, insertion) = try Self.insert(("env", .object(additions)), into: original, at: nil, hasMembers: !root.isEmpty)
            }
        }
        var updated = original
        updated.insert(contentsOf: insertion, at: offset)
        if integration != .codex { _ = try Self.json(updated) }
        self.original = original
        self.updated = updated
        receipt = Receipt(file: path.path, integration: integration, insertion: insertion)
    }

    package func apply() throws {
        try SecureFiles.writeAtomically(updated, to: URL(fileURLWithPath: receipt.file), replacing: original)
    }

    private static func json(_ data: Data) throws -> [String: JSON] {
        guard let value = try? Codec.decoder().decode(JSON.self, from: data).object else { throw Failure.incompatible }
        return value
    }

    private static func insert(_ member: (String, JSON), into data: Data, at key: String?, hasMembers: Bool) throws -> (Int, Data) {
        let insertion = String(decoding: try Codec.encoder().encode([member.0: member.1]), as: UTF8.self)
        let offset = try objectOffset(in: data, key: key)
        return (offset, fragment(String(insertion.dropFirst().dropLast()), hasMembers: hasMembers, context: data))
    }

    private static func fragment(_ fields: String, hasMembers: Bool, context: Data) -> Data {
        let newline = context.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
        return Data((newline + "  " + fields + (hasMembers ? "," : "") + newline).utf8)
    }

    private static func objectOffset(in data: Data, key: String?) throws -> Int {
        let bytes = [UInt8](data)
        let space: Set<UInt8> = [9, 10, 13, 32]
        guard let root = bytes.firstIndex(where: { !space.contains($0) }), bytes[root] == 123 else { throw Failure.incompatible }
        guard let key else { return root + 1 }
        var index = root + 1
        var depth = 1
        var result: Int?
        while index < bytes.count {
            switch bytes[index] {
            case 123, 91: depth += 1
            case 125, 93: depth -= 1
            case 34:
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != 34 {
                    index += bytes[index] == 92 ? 2 : 1
                }
                guard index < bytes.count else { throw Failure.incompatible }
                if depth == 1, (try? Codec.decoder().decode(String.self, from: Data(bytes[start...index]))) == key {
                    var next = index + 1
                    while next < bytes.count && space.contains(bytes[next]) { next += 1 }
                    if next < bytes.count && bytes[next] == 58 {
                        next += 1
                        while next < bytes.count && space.contains(bytes[next]) { next += 1 }
                        guard next < bytes.count, bytes[next] == 123, result == nil else { throw Failure.conflict }
                        result = next + 1
                    }
                }
            default: break
            }
            index += 1
        }
        guard let result else { throw Failure.conflict }
        return result
    }
}
