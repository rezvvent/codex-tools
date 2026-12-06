import Crypto
import Domain
import Foundation
import NIOCore

package struct Upstream: Sendable {
    package let profileID: UUID
    package let profile: APIProfile
    package let key: String

    package init(profileID: UUID, profile: APIProfile, key: String, kind: ProfileKind,
                 allowTestLoopback: Bool = false) throws {
        let endpoint = profile.endpoint
        let host = endpoint.host?.lowercased()
        let loopback = (host == "127.0.0.1" || host == "::1") && allowTestLoopback
        guard kind != .chatGPT, endpoint.scheme == "https" || (endpoint.scheme == "http" && loopback),
              host != nil, endpoint.user == nil, endpoint.password == nil, endpoint.fragment == nil,
              endpoint.query == nil, !endpoint.path.contains(".."),
              kind != .openAI || endpoint.absoluteString == "https://api.openai.com/v1" || loopback,
              kind != .openAI || profile.adapter == .openAI,
              Self.validCredential(key), profile.models.count <= 250, profile.aliases.count <= 150,
              profile.models.allSatisfy(Self.validModel), profile.aliases.allSatisfy({
                  Self.validModel($0.key) && Self.validModel($0.value) && profile.models.contains($0.value)
              }), profile.project.map(Self.validModel) != false else { throw Failure.invalidInput }
        try profile.routing?.validate(models: profile.models)
        self.profileID = profileID
        self.profile = profile
        self.key = key
    }

    func replacingRouting(_ routing: ModelRouting) throws -> Upstream {
        try routing.validate(models: profile.models)
        var profile = profile
        profile.routing = routing
        return Upstream(profileID: profileID, validatedProfile: profile, key: key)
    }

    private init(profileID: UUID, validatedProfile: APIProfile, key: String) {
        self.profileID = profileID
        profile = validatedProfile
        self.key = key
    }

    package static func validModel(_ value: String) -> Bool { ModelRoute.validName(value) }

    package static func validCredential(_ value: String) -> Bool {
        (12...4096).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

package struct GatewayRoute: Sendable {
    package var client: GatewayClient
    package let upstream: Upstream
    let digest: [UInt8]

    package init(client: GatewayClient, upstream: Upstream, key: String) throws {
        guard Upstream.validCredential(key) else { throw Failure.invalidInput }
        try self.init(client: client, upstream: upstream, digest: Self.keyDigest(key))
    }

    package init(client: GatewayClient, upstream: Upstream, digest: [UInt8]) throws {
        guard digest.count == 32, client.profileID == upstream.profileID, (1...3000).contains(client.rpm),
              !client.models.isEmpty, client.models.count <= 250,
              client.models.allSatisfy({ upstream.profile.models.contains($0) }),
              client.dailyTokenBudget.map({ $0 > 0 }) ?? true,
              client.activeHours.map({ $0.allSatisfy { (0...23).contains($0) } }) ?? true,
              client.allowedIPs.map({ $0.count <= 100 && !$0.isEmpty && $0.allSatisfy { Self.address($0) != nil } }) ?? true
        else { throw Failure.invalidInput }
        self.client = client
        self.upstream = upstream
        self.digest = digest
    }
    package static func keyDigest(_ key: String) -> [UInt8] { Array(SHA256.hash(data: Data(key.utf8))) }

    package static func address(_ value: String) -> String? {
        (try? SocketAddress(ipAddress: value, port: 0))?.ipAddress
    }

}

package struct GatewayObservation: Codable, Equatable, Sendable {
    package var requestsPerMinuteLimit: Int?
    package var tokensPerMinuteLimit: Int?
    package var remainingRequests: Int?
    package var remainingTokens: Int?
    package let observedAt: Date
    package init(requestsPerMinuteLimit: Int? = nil, tokensPerMinuteLimit: Int? = nil,
                 remainingRequests: Int? = nil, remainingTokens: Int? = nil, observedAt: Date = .now) {
        self.requestsPerMinuteLimit = requestsPerMinuteLimit
        self.tokensPerMinuteLimit = tokensPerMinuteLimit
        self.remainingRequests = remainingRequests
        self.remainingTokens = remainingTokens
        self.observedAt = observedAt
    }
}

package struct GatewayStatus: Codable, Equatable, Sendable {
    package let port: Int?
    package let active: Int
    package let authorizedClients: Int
    package let completed: Int
    package let observations: [UUID: GatewayObservation]
}

struct APIError: Error, Sendable {
    let code: Int
    let message: String
    var retryAfter: Int? = nil
}

actor GatewayPolicy {
    private struct ReplyID: Hashable {
        let client: UUID
        let provider: UUID
        let response: String
    }

    private var routes: [GatewayRoute] = []
    private var revision: UInt64 = 0
    private var updating = false
    private var timing: [UUID: [ContinuousClock.Instant]] = [:]
    private var busy: [UUID: Int] = [:]
    private var responses: [ReplyID: Date] = [:]
    private var completed = 0
    private var observations: [UUID: GatewayObservation] = [:]
    private let budget: @Sendable (UUID, Date) async -> Int

    init(budget: @escaping @Sendable (UUID, Date) async -> Int) { self.budget = budget }

    func update(_ routes: [GatewayRoute], revision: UInt64) {
        guard revision > self.revision else { return }
        self.revision = revision
        self.routes = routes
    }

    func status(_ port: Int?) -> GatewayStatus {
        GatewayStatus(port: port, active: busy.values.reduce(0, +), authorizedClients: routes.filter { allowed($0.client) }.count,
                      completed: completed, observations: observations)
    }

    func clients() -> [GatewayClient] { routes.map(\.client) }

    func rules() -> [String: ModelRouting] {
        Dictionary(routes.compactMap { route in
            route.upstream.profile.routing.map { (route.upstream.profileID.uuidString, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    func updateRule(_ provider: UUID, _ routing: ModelRouting, save: GatewayService.SetRouting) async throws {
        guard !updating else { throw APIError(code: 409, message: "Another configuration update is in progress") }
        updating = true
        defer { updating = false }
        let matching = routes.filter { $0.upstream.profileID == provider }
        guard !matching.isEmpty else { throw APIError(code: 404, message: "API project not found") }
        let replacements = try matching.map { try GatewayRoute(client: $0.client, upstream: $0.upstream.replacingRouting(routing), digest: $0.digest) }
        let next = Dictionary(uniqueKeysWithValues: replacements.map { ($0.client.id, $0) })
        try await save(provider, routing)
        routes = routes.map { next[$0.client.id] ?? $0 }
    }

    enum Change: Sendable { case update(JSON), revoke, rotate(String) }

    func changeClient(_ id: UUID, _ change: Change, save: GatewayService.SetClient) async throws -> GatewayClient {
        guard !updating else { throw APIError(code: 409, message: "Another configuration update is in progress") }
        updating = true
        defer { updating = false }
        guard let old = routes.first(where: { $0.client.id == id }) else { throw APIError(code: 404, message: "Client not found") }
        var client = old.client
        var replacement: [UInt8]?
        switch change {
        case .update(let json):
            let allowed = Set(["enabled", "models", "rpm", "expiresAt", "activeHours", "allowedIPs", "dailyTokenBudget"])
            guard let fields = json.object, !fields.isEmpty, Set(fields.keys).isSubset(of: allowed) else {
                throw APIError(code: 400, message: "Invalid client fields")
            }
            if let value = fields["enabled"] {
                guard let enabled = value.bool, !enabled || client.revoked != true else { throw Failure.invalidInput }
                client.enabled = enabled
            }
            if let value = fields["models"] { client.models = try value.decoded([String].self) }
            if let value = fields["rpm"] { client.rpm = try value.decoded(Int.self) }
            if let value = fields["expiresAt"] { client.expiresAt = try value.decoded(Date?.self) }
            if let value = fields["activeHours"] { client.activeHours = try value.decoded([Int]?.self) }
            if let value = fields["allowedIPs"] { client.allowedIPs = try value.decoded([String]?.self) }
            if let value = fields["dailyTokenBudget"] { client.dailyTokenBudget = try value.decoded(Int?.self) }
        case .revoke:
            client.enabled = false
            client.revoked = true
        case .rotate(let key):
            guard Upstream.validCredential(key) else { throw Failure.invalidInput }
            let digest = Array(SHA256.hash(data: Data(key.utf8)))
            guard !routes.contains(where: {
                Self.same($0.digest, digest) || Self.same(Array(SHA256.hash(data: Data($0.upstream.key.utf8))), digest)
            }) else { throw Failure.conflict }
            replacement = digest
            client.revoked = false
            client.enabled = true
        }
        let next = try GatewayRoute(client: client, upstream: old.upstream, digest: replacement ?? old.digest)
        try await save(client, replacement)
        guard let position = routes.firstIndex(where: { $0.client.id == id }) else { throw Failure.notFound }
        routes[position] = next
        return client
    }

    private func allowed(_ client: GatewayClient) -> Bool {
        client.enabled && client.revoked != true && (client.expiresAt ?? .distantFuture) > .now &&
            (client.activeHours?.contains(Calendar.current.component(.hour, from: .now)) ?? true)
    }

    private func allowed(_ client: GatewayClient, peer: String?) -> Bool {
        guard allowed(client) else { return false }
        guard let networks = client.allowedIPs else { return true }
        return peer != nil && networks.contains { GatewayRoute.address($0) == peer }
    }

    func authorize(_ key: String, peer: String?) throws -> GatewayRoute {
        let digest = Array(SHA256.hash(data: Data(key.utf8)))
        guard let route = routes.first(where: { Self.same($0.digest, digest) }) else {
            throw APIError(code: 401, message: "Invalid gateway credential")
        }
        guard allowed(route.client, peer: peer) else { throw APIError(code: 403, message: "Client access is disabled, expired, or outside policy") }
        return route
    }

    func stillAuthorized(_ route: GatewayRoute, peer: String?) -> Bool {
        routes.contains { $0.client.id == route.client.id && Self.same($0.digest, route.digest) && allowed($0.client, peer: peer) }
    }

    func begin(_ route: GatewayRoute, peer: String?) async throws {
        let id = route.client.id
        guard stillAuthorized(route, peer: peer) else { throw APIError(code: 403, message: "Client access changed") }
        let now = ContinuousClock.now
        var recent = timing[id, default: []].filter { $0.duration(to: now) < .seconds(60) }
        if recent.count >= route.client.rpm {
            let time = recent.first?.duration(to: now).components.seconds ?? 0
            throw APIError(code: 429, message: "Local request limit reached", retryAfter: Int(max(1, 60 - time)))
        }
        let active = busy[id, default: 0]
        if active >= (route.client.dailyTokenBudget == nil ? 3 : 1) || busy.values.reduce(0, +) >= 16 {
            throw APIError(code: 503, message: "Gateway is at capacity", retryAfter: 1)
        }
        busy[id] = active + 1
        do {
            if let limit = route.client.dailyTokenBudget {
                let used = await budget(id, Calendar.current.startOfDay(for: .now))
                if used >= limit { throw APIError(code: 429, message: "Local token budget reached") }
            }
            guard stillAuthorized(route, peer: peer) else { throw APIError(code: 403, message: "Client access changed") }
            recent.append(now)
            timing[id] = recent
        } catch { finish(route, counted: false); throw error }
    }

    func finish(_ route: GatewayRoute, counted: Bool = true) {
        let id = route.client.id
        if let count = busy[id], count > 1 { busy[id] = count - 1 } else { busy[id] = nil }
        if counted { completed += 1 }
    }

    func observe(_ observation: GatewayObservation, for profile: UUID) { observations[profile] = observation }

    func hasResponse(_ id: String, route: GatewayRoute) -> Bool {
        let key = ReplyID(client: route.client.id, provider: route.upstream.profileID, response: id)
        return (responses[key] ?? .distantPast) > Date.now.addingTimeInterval(-86400)
    }

    func remember(_ id: String, route: GatewayRoute) {
        guard Upstream.validModel(id), id.hasPrefix("resp_") else { return }
        if responses.count > 5000 {
            responses = responses.filter { $0.value > Date.now.addingTimeInterval(-86400) }
        }
        guard responses.count <= 5000 else { return }
        responses[ReplyID(client: route.client.id, provider: route.upstream.profileID, response: id)] = .now
    }

    static func same(_ first: [UInt8], _ second: [UInt8]) -> Bool {
        guard first.count == second.count else { return false }
        return zip(first, second).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
