import Domain
import Foundation
import Storage

package struct Contract: Sendable {
    private let requests: [String: JSON]
    private let responses: [String: JSON]
    package let experimental: Bool
    package let deviceCode: Bool
    package var methods: [String] { requests.keys.sorted() }

    package static let required: Set<String> = [
        "initialize", "config/read", "account/read", "account/login/start", "account/login/cancel", "account/logout",
        "account/rateLimits/read", "thread/list", "thread/read", "thread/start", "thread/resume", "turn/start", "turn/interrupt"
    ]

    private static let responseFiles = [
        "initialize": "v1/InitializeResponse", "config/read": "v2/ConfigReadResponse",
        "config/batchWrite": "v2/ConfigWriteResponse",
        "account/read": "v2/GetAccountResponse", "account/login/start": "v2/LoginAccountResponse",
        "account/login/cancel": "v2/CancelLoginAccountResponse", "account/logout": "v2/LogoutAccountResponse",
        "account/rateLimits/read": "v2/GetAccountRateLimitsResponse",
        "account/rateLimitResetCredit/consume": "v2/ConsumeAccountRateLimitResetCreditResponse",
        "account/sendAddCreditsNudgeEmail": "v2/SendAddCreditsNudgeEmailResponse",
        "account/usage/read": "v2/GetAccountTokenUsageResponse",
        "accountSession/list": "v2/AccountSessionsResponse", "accountSession/switch": "v2/AccountSessionsSwitchResponse",
        "thread/list": "v2/ThreadListResponse", "thread/read": "v2/ThreadReadResponse",
        "thread/start": "v2/ThreadStartResponse", "thread/resume": "v2/ThreadResumeResponse",
        "thread/inject_items": "v2/ThreadInjectItemsResponse",
        "turn/start": "v2/TurnStartResponse", "turn/interrupt": "v2/TurnInterruptResponse", "model/list": "v2/ModelListResponse"
    ]

    package init(directory: URL, experimental: Bool) throws {
        func schema(_ name: String) throws -> JSON {
            let url = directory.appendingPathComponent(name + ".json")
            return try Codec.decoder().decode(JSON.self, from: SecureFiles.read(url, maxBytes: 16 * 1024 * 1024))
        }
        let variants = try schema("ClientRequest")
        let values = variants["oneOf"].array ?? variants["anyOf"].array ?? []
        let pairs = values.compactMap { schema -> (String, JSON)? in
            let field = schema["properties"]["method"]
            guard let method = field["enum"].array?.first?.string ?? field["const"].string else { return nil }
            return (method, schema)
        }
        let requests = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        guard Self.required.isSubset(of: requests.keys) else { throw Failure.incompatible }
        self.requests = requests
        var responses: [String: JSON] = [:]
        for (method, name) in Self.responseFiles where requests[method] != nil {
            if let value = try? schema(name) { responses[method] = value }
        }
        guard Self.required.isSubset(of: responses.keys),
              responses["initialize"]?["properties"]["codexHome"]["allOf"].array != nil ||
              responses["initialize"]?["properties"]["codexHome"].object != nil else { throw Failure.incompatible }
        self.responses = responses
        self.experimental = experimental
        let login = try schema("v2/LoginAccountParams")
        self.deviceCode = login["oneOf"].array?.contains {
            $0["properties"]["type"]["enum"].array?.contains(.string("chatgptDeviceCode")) == true
        } == true
    }

    package func supports(_ method: String) -> Bool { requests[method] != nil && responses[method] != nil }

    package func validate(_ result: JSON, for method: String) throws {
        guard let schema = responses[method], Self.valid(result, by: schema, root: schema) else {
            throw Failure.incompatible
        }
    }

    private static func valid(_ value: JSON, by schema: JSON, root: JSON, depth: Int = 0) -> Bool {
        guard depth < 5 else { return true }
        if let reference = schema["$ref"].string,
           reference.hasPrefix("#/definitions/") {
            return valid(value, by: root["definitions"][String(reference.dropFirst(14))], root: root, depth: depth + 1)
        }
        if let alternatives = schema["oneOf"].array ?? schema["anyOf"].array {
            return alternatives.contains { valid(value, by: $0, root: root, depth: depth + 1) }
        }
        if let all = schema["allOf"].array,
           !all.allSatisfy({ valid(value, by: $0, root: root, depth: depth + 1) }) { return false }
        let types = schema["type"].array?.compactMap(\.string) ?? schema["type"].string.map { [$0] } ?? []
        if !types.isEmpty {
            let matches = types.contains { type in
                switch type {
                case "object": value.object != nil
                case "array": value.array != nil
                case "string": value.string != nil
                case "integer": value.int != nil
                case "number": value.double != nil
                case "boolean": value.bool != nil
                case "null": value == .null
                default: true
                }
            }
            guard matches else { return false }
        }
        if let allowed = schema["enum"].array {
            // Unknown status enums still reach the domain decoder. Variant discriminators remain strict.
            if schema["title"].string?.hasSuffix("Type") == true && !allowed.contains(value) { return false }
        }
        if let required = schema["required"].array, let dictionary = value.object {
            for field in required.compactMap(\.string) {
                guard let content = dictionary[field] else { return false }
                let definition = schema["properties"][field]
                if !valid(content, by: definition, root: root, depth: depth + 1) { return false }
            }
        }
        return true
    }
}

package actor RuntimeCatalog {
    private struct Key: Hashable {
        let path: String
        let modification: Date?
        let experimental: Bool
    }
    private var contracts: [Key: Contract] = [:]
    private var loading: [Key: Task<Contract, Error>] = [:]

    package init() {}

    package func contract(for binary: RuntimeBinary, experimental: Bool = false) async throws -> Contract {
        let url = URL(fileURLWithPath: binary.path)
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let key = Key(path: binary.path, modification: modified, experimental: experimental)
        if let contract = contracts[key] { return contract }
        if let task = loading[key] { return try await task.value }
        let task = Task {
            let work = try SecureFiles.directory(FileManager.default.temporaryDirectory
                .appendingPathComponent("switchboard-schema-" + UUID().uuidString, isDirectory: true))
            defer { try? FileManager.default.removeItem(at: work) }
            var arguments = ["app-server", "generate-json-schema", "--out", work.path]
            if experimental { arguments.append("--experimental") }
            _ = try await Command.capture(binary.path, arguments, cwd: work, timeout: 15)
            return try Contract(directory: work, experimental: experimental)
        }
        loading[key] = task
        defer { loading[key] = nil }
        let contract = try await task.value
        contracts[key] = contract
        return contract
    }
}
