import Domain
import Foundation
import Gateway
import Storage
import Testing

private actor RecordedUsage {
    var samples: [UsageSample] = []
    func append(_ sample: UsageSample) { samples.append(sample) }
}

private struct ServiceRequest: Sendable {
    let port: Int
    let token: String?
    var uri = "/v1/responses"
    var payload: [String: JSON]?
    var headers: [String: String] = [:]

    func make() throws -> URLRequest {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)" + uri))
        var request = URLRequest(url: url, timeoutInterval: 12)
        if let payload {
            request.httpMethod = "POST"
            request.httpBody = try Codec.encoder().encode(payload)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return request
    }
}

private struct ServiceResponse {
    let status: Int
    let body: String
    let retryAfter: String?
    let tokenLimit: String?
}

private func send(_ spec: ServiceRequest) async throws -> ServiceResponse {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (data, response) = try await session.data(for: spec.make())
    let http = try #require(response as? HTTPURLResponse)
    return ServiceResponse(status: http.statusCode, body: String(decoding: data, as: UTF8.self),
                           retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                           tokenLimit: http.value(forHTTPHeaderField: "x-ratelimit-limit-tokens"))
}

private func withGateway(_ test: (GatewayService, RecordedUsage, Int, Int, URL) async throws -> Void) async throws {
    let paths = try testWorkspace()
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [try fixturePath("mock_upstream.py").path, paths.root.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    defer {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }
    let upstreamPort = try await eventually {
        let content = try? String(contentsOf: paths.root.appendingPathComponent("port"), encoding: .utf8)
        return content.flatMap(Int.init)
    }
    let samples = RecordedUsage()
    let gateway = GatewayService(record: { await samples.append($0) })
    let port = try #require(try await gateway.start(GatewayNetwork(port: 0)).port)
    do {
        try await test(gateway, samples, port, upstreamPort, paths.root)
    } catch { try? await gateway.stop(); throw error }
    try await gateway.stop()
    #expect(await gateway.status().port == nil)
}

private let upstreamSecret = "fixture-secret-upstream-0001"
private let localKey = "fixture-gateway-local-0001"
private let otherKey = "fixture-gateway-local-0002"
private let expiredKey = "fixture-gateway-expired-0001"

private func makeRoute(port: Int, key: String, expires: Date? = nil, rpm: Int = 40, label: String = "fixture",
                       profileID: UUID = UUID()) throws -> GatewayRoute {
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1"))
    let configuration = APIProfile(endpoint: url, project: "fixture-project", adapter: .openAI,
                                   models: ["fixture-model"], aliases: ["quick": "fixture-model"])
    let upstream = try Upstream(profileID: profileID, profile: configuration, key: upstreamSecret,
                                kind: .openAI, allowTestLoopback: true)
    let client = GatewayClient(label: label, profileID: profileID, models: ["fixture-model"],
                               rpm: rpm, expiresAt: expires)
    return try GatewayRoute(client: client, upstream: upstream, key: key)
}

private func input(_ text: String, stream: Bool = false) -> [String: JSON] {
    ["model": .string("quick"), "input": .string(text), "stream": .bool(stream)]
}

@Test func gatewayStreamsToolsRedactsSplitSecretsAndEnforcesResponseScope() async throws {
    try await withGateway { gateway, samples, port, upstreamPort, _ in
        let route = try makeRoute(port: upstreamPort, key: localKey)
        // Each client is still a separate authorization scope when they share the same upstream project.
        let alternate = try makeRoute(port: upstreamPort, key: otherKey, profileID: route.client.profileID)
        let expired = try makeRoute(port: upstreamPort, key: expiredKey, expires: .now.addingTimeInterval(-3600))
        await gateway.configure([route, alternate, expired])
        #expect(try await send(.init(port: port, token: nil, uri: "/health/live")).status == 200)
        #expect(try await send(.init(port: port, token: nil, uri: "/health/ready")).status == 200)
        #expect(try await send(.init(port: port, token: "invalid-fixture-key", uri: "/v1/models")).status == 401)
        #expect(try await send(.init(port: port, token: expiredKey, uri: "/v1/models")).status == 403)
        let catalog = try await send(.init(port: port, token: localKey, uri: "/v1/models"))
        #expect(catalog.status == 200)
        #expect(catalog.body.contains("quick"))
        #expect(catalog.body.contains("fixture-model"))
        #expect(try await send(.init(port: port, token: localKey, payload: input("anything"),
                                     headers: ["OpenAI-Project": "different-project"])).status == 400)

        let stream = try await send(.init(port: port, token: localKey, payload: input("tool", stream: true)))
        #expect(stream.status == 200)
        #expect(stream.body.contains("function_call"))
        #expect(stream.body.contains("fixture_tool"))
        #expect(stream.body.contains("data: "))
        #expect(stream.body.contains("response.completed"))
        #expect(stream.body.contains("[redacted]"))
        #expect(!stream.body.contains(upstreamSecret))
        #expect(!stream.body.contains(localKey))
        #expect(stream.tokenLimit == "2000")

        let record = try await eventually {
            await samples.samples.first { $0.clientID == route.client.id && $0.input == 17 }
        }
        #expect(record.output == 6)
        #expect(record.model == "fixture-model")
        let observation = await gateway.status().observations[route.client.profileID]
        #expect(observation?.tokensPerMinuteLimit == 2000)

        var continuation = input("continue")
        continuation["previous_response_id"] = .string("resp_fixture_scope")
        #expect(try await send(.init(port: port, token: otherKey, payload: continuation)).status == 403)
        let own = try await send(.init(port: port, token: localKey, payload: continuation))
        #expect(own.status == 200)
        #expect(own.body.contains("resp_fixture_scope"))
        let upstreamLimit = try await send(.init(port: port, token: localKey, payload: input("retry")))
        #expect(upstreamLimit.status == 429)
        #expect(upstreamLimit.retryAfter == "9")
        #expect(!upstreamLimit.body.contains(upstreamSecret))
        let redirect = try await send(.init(port: port, token: localKey, payload: input("redirect")))
        #expect(redirect.status == 502)
        #expect(!redirect.body.contains(upstreamSecret))

        await gateway.configure([alternate])
        #expect(try await send(.init(port: port, token: localKey, uri: "/v1/models")).status == 401)
    }
}

@Test func gatewayLocallyThrottlesWithoutSwitchingUpstreamProject() async throws {
    try await withGateway { gateway, samples, port, upstreamPort, _ in
        await gateway.configure([try makeRoute(port: upstreamPort, key: localKey, rpm: 1)])
        #expect(try await send(.init(port: port, token: localKey, payload: input("first"))).status == 200)
        let throttled = try await send(.init(port: port, token: localKey, payload: input("second")))
        #expect(throttled.status == 429)
        #expect(throttled.retryAfter.flatMap(Int.init).map { $0 > 0 } == true)
        #expect(await samples.samples.count == 1)
    }
}

@Test func clientCancellationClosesTheUpstreamStreamingRequest() async throws {
    try await withGateway { gateway, samples, port, upstreamPort, directory in
        await gateway.configure([try makeRoute(port: upstreamPort, key: localKey)])
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let call = Task {
            let (bytes, _) = try await session.bytes(for: ServiceRequest(port: port, token: localKey, payload: input("cancel", stream: true)).make())
            for try await _ in bytes { try Task.checkCancellation() }
        }
        _ = try await eventually { FileManager.default.fileExists(atPath: directory.appendingPathComponent("started").path) ? true : nil }
        call.cancel()
        _ = await call.result
        _ = try await eventually { FileManager.default.fileExists(atPath: directory.appendingPathComponent("cancelled").path) ? true : nil }
        let sample = try await eventually { await samples.samples.first }
        #expect(sample.status == 499)
    }
}

@Test func gatewayRoutesConfiguredNativeAnthropicAndGeminiProtocols() async throws {
    try await withGateway { gateway, samples, port, upstreamPort, _ in
        let anthropicID = UUID()
        let geminiID = UUID()
        let host = "http://127.0.0.1:\(upstreamPort)"
        let anthropic = try Upstream(
            profileID: anthropicID,
            profile: APIProfile(endpoint: try #require(URL(string: host + "/v1")),
                                adapter: .anthropic, models: ["fixture-model"], aliases: ["quick": "fixture-model"]),
            key: upstreamSecret, kind: .organization, allowTestLoopback: true
        )
        let gemini = try Upstream(
            profileID: geminiID,
            profile: APIProfile(endpoint: try #require(URL(string: host + "/v1beta")),
                                adapter: .gemini, models: ["fixture-model"], aliases: ["quick": "fixture-model"]),
            key: upstreamSecret, kind: .organization, allowTestLoopback: true
        )
        await gateway.configure([
            try GatewayRoute(client: GatewayClient(label: "Anthropic", profileID: anthropicID, models: ["fixture-model"]),
                             upstream: anthropic, key: localKey),
            try GatewayRoute(client: GatewayClient(label: "Gemini", profileID: geminiID, models: ["fixture-model"]),
                             upstream: gemini, key: otherKey)
        ])
        let messages: [String: JSON] = [
            "model": .string("quick"), "max_tokens": .integer(8),
            "messages": .array([.object(["role": .string("user"), "content": .string("Local fixture")])])
        ]
        let a = try await send(.init(port: port, token: nil, uri: "/v1/messages?beta=true", payload: messages,
                                     headers: ["x-api-key": localKey, "anthropic-version": "2024-01-01",
                                               "anthropic-beta": "tools-2024-04-04, fixture-beta"]))
        #expect(a.status == 200)
        #expect(a.body.contains("native Anthropic"))
        #expect(a.body.contains("fixture-model"))
        #expect(try await send(.init(port: port, token: localKey, uri: "/v1/messages?beta=false", payload: messages)).status == 404)
        let content: [String: JSON] = [
            "contents": .array([.object(["parts": .array([.object(["text": .string("Local fixture")])])])])
        ]
        let g = try await send(.init(port: port, token: nil, uri: "/v1beta/models/quick:generateContent", payload: content,
                                     headers: ["x-goog-api-key": otherKey]))
        #expect(g.status == 200)
        #expect(g.body.contains("native Gemini"))
        #expect(try await send(.init(port: port, token: otherKey, uri: "/v1/messages", payload: messages)).status == 404)
        let recorded = try await eventually {
            let entries = await samples.samples
            return entries.count == 2 ? entries : nil
        }
        #expect(recorded.first(where: { $0.profileID == anthropicID })?.output == 4)
        #expect(recorded.first(where: { $0.profileID == geminiID })?.output == 8)
    }
}

@Test func managementUsesSeparateAuthorityAndUpdatesClientPolicy() async throws {
    let gateway = GatewayService(saveClient: { _, _ in }, saveRouting: { _, _ in }, readMetrics: { ["rpm": .integer(0)] })
    let admin = "fixture-management-credential"
    let rotated = "fixture-rotated-client-key"
    let bind = try makeRoute(port: 54321, key: localKey)
    await gateway.configure([bind])
    let port = try #require(try await gateway.start(GatewayNetwork(port: 0, adminKey: admin)).port)
    let id = bind.client.id.uuidString
    let clientPath = "/management/v1/clients/" + id
    func control(_ method: String, _ path: String, _ payload: [String: JSON]? = nil) async throws -> ServiceResponse {
        let options = ServiceRequest(port: port, token: admin, uri: path, payload: payload)
        var request = try options.make()
        request.httpMethod = method
        let (data, reply) = try await URLSession.shared.data(for: request)
        let http = try #require(reply as? HTTPURLResponse)
        return ServiceResponse(status: http.statusCode, body: String(decoding: data, as: UTF8.self), retryAfter: nil, tokenLimit: nil)
    }
    do {
        #expect(try await send(.init(port: port, token: localKey, uri: "/management/v1/clients")).status == 401)
        #expect(try await send(.init(port: port, token: admin, uri: "/v1/models")).status == 401)
        #expect(try await control("GET", "/management/v1/metrics").status == 200)
        #expect(try await control("PATCH", clientPath, ["allowedIPs": .array([.string("127.0.0.2")])]).status == 200)
        #expect(try await send(.init(port: port, token: localKey, uri: "/v1/models")).status == 403)
        #expect(try await control("PATCH", clientPath, ["allowedIPs": .array([.string("127.0.0.1")])]).status == 200)
        #expect(try await send(.init(port: port, token: localKey, uri: "/v1/models")).status == 200)
        #expect(try await control("DELETE", clientPath).status == 200)
        #expect(try await control("PATCH", clientPath, ["enabled": .bool(true)]).status == 400)
        let result = try await control("POST", clientPath + "/rotate", ["key": .string(rotated)])
        #expect(result.status == 200)
        #expect(!result.body.contains(rotated))
        #expect(try await send(.init(port: port, token: localKey, uri: "/v1/models")).status == 401)
        #expect(try await send(.init(port: port, token: rotated, uri: "/v1/models")).status == 200)
        let routing = ModelRouting(rules: [ModelRouteRule(pattern: "group", candidates: ["fixture-model"])])
        let configuration = try #require(try JSON.encode(routing).object)
        let rulePath = "/management/v1/rules/" + bind.client.profileID.uuidString
        #expect(try await control("PUT", rulePath, configuration).status == 200)
        let rules = try await control("GET", "/management/v1/rules")
        #expect(rules.status == 200 && rules.body.contains("group"))
    } catch { try? await gateway.stop(); throw error }
    try await gateway.stop()
}
