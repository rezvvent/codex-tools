import Domain
import Foundation
import Gateway

struct Configuration: Decodable, Sendable {
    struct Listener: Decodable, Sendable {
        var host: String?
        var port: Int?
        var certificateFile: String?
        var privateKeyFile: String?
        var allowedIPs: [String]?
        var proxyHost: String?
        var proxyPort: Int?
        var caFile: String?
        var adminKeyFile: String?
        var panel: Bool?
    }

    struct Provider: Decodable, Sendable {
        let id: UUID
        let kind: ProfileKind
        var endpoint: URL?
        var project: String?
        var adapter: Adapter?
        let models: [String]
        var aliases: [String: String]?
        var routing: ModelRouting?
        let apiKeyFile: String
    }

    struct Client: Decodable, Sendable {
        let id: UUID
        let label: String
        let providerID: UUID
        let keyFile: String
        let models: [String]
        var rpm: Int?
        var enabled: Bool?
        var activeHours: [Int]?
        var expiresAt: Date?
        var dailyTokenBudget: Int?
        var allowedIPs: [String]?
    }

    let version: Int
    var listener: Listener?
    let upstreams: [Provider]
    let clients: [Client]
    var stateDirectory: String?
    var retentionDays: Int?

    static func read(from path: String) throws -> Configuration {
        let data = try LocalFiles.read(path, limit: 1_048_576)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: data)
    }

    func resolve(state: HeadlessState) throws -> Resolved {
        guard version == 1, upstreams.count <= 250, clients.count <= 2000,
              (1...90).contains(retentionDays ?? 30),
              Set(upstreams.map(\.id)).count == upstreams.count,
              Set(clients.map(\.id)).count == clients.count else { throw Failure.invalidInput }
        let network = try makeNetwork()
        var providers: [UUID: Upstream] = [:]
        for provider in upstreams {
            let official = provider.kind == .openAI
            guard let endpoint = provider.endpoint ?? (official ? URL(string: "https://api.openai.com/v1") : nil),
                  !provider.models.isEmpty, Set(provider.models).count == provider.models.count else {
                throw Failure.invalidInput
            }
            let api = APIProfile(endpoint: endpoint, project: provider.project, adapter: provider.adapter ?? .openAI,
                                 models: provider.models, aliases: provider.aliases ?? [:], routing: state.routes[provider.id] ?? provider.routing)
            providers[provider.id] = try Upstream(profileID: provider.id, profile: api,
                                                 key: LocalFiles.secret(provider.apiKeyFile), kind: provider.kind)
        }
        let upstreamKeys = Set(providers.values.map(\.key))
        if let management = network.adminKey, upstreamKeys.contains(management) { throw Failure.invalidInput }
        var digests = Set(upstreamKeys.map(GatewayRoute.keyDigest))
        if let management = network.adminKey { digests.insert(GatewayRoute.keyDigest(management)) }
        var routes: [GatewayRoute] = []
        for client in clients {
            guard let upstream = providers[client.providerID], !client.label.isEmpty, client.label.utf8.count <= 120,
                  client.label.rangeOfCharacter(from: .controlCharacters) == nil,
                  Set(client.models).count == client.models.count,
                  client.dailyTokenBudget == nil || stateDirectory != nil else { throw Failure.invalidInput }
            let digest: [UInt8]
            if let stored = state.keyDigests[client.id] { digest = stored }
            else {
                let key = try LocalFiles.secret(client.keyFile)
                guard Upstream.validCredential(key) else { throw Failure.invalidInput }
                digest = GatewayRoute.keyDigest(key)
            }
            guard digests.insert(digest).inserted else { throw Failure.invalidInput }
            var access = GatewayClient(id: client.id, label: client.label, profileID: client.providerID,
                                       models: client.models, rpm: client.rpm ?? 30, expiresAt: client.expiresAt)
            access.enabled = state.switches[client.id] ?? client.enabled ?? true
            access.activeHours = client.activeHours
            access.dailyTokenBudget = client.dailyTokenBudget
            access.allowedIPs = client.allowedIPs
            if let stored = state.clientSettings[client.id] {
                guard stored.profileID == access.profileID else { throw Failure.conflict }
                access = stored
            }
            routes.append(try GatewayRoute(client: access, upstream: upstream, digest: digest))

        }
        return Resolved(network: network, routes: routes, upstreamCount: providers.count)
    }

    private func makeNetwork() throws -> GatewayNetwork {
        let host = listener?.host ?? "127.0.0.1"
        let port = listener?.port ?? 8427
        let certificate = listener?.certificateFile
        let privateKey = listener?.privateKeyFile
        let allowed = listener?.allowedIPs ?? []
        let management = try listener?.adminKeyFile.map(LocalFiles.secret)
        let panel = listener?.panel ?? false
        let proxyHost = listener?.proxyHost
        let proxyPort = listener?.proxyPort
        let local = host == "127.0.0.1" || host == "::1"
        guard (1...65535).contains(port), LocalFiles.isIPAddress(host),
              allowed.count <= 500, allowed.allSatisfy(LocalFiles.isIPAddress),
              (certificate == nil) == (privateKey == nil),
              local || (certificate != nil && !allowed.isEmpty && !clients.isEmpty),
              !panel || management != nil,
              (proxyHost == nil) == (proxyPort == nil),
              proxyPort.map({ (1...65535).contains($0) }) ?? true,
              proxyHost.map({ !$0.isEmpty && $0.utf8.count <= 255 && !$0.contains(where: \.isWhitespace) }) ?? true else {
            throw Failure.invalidInput
        }
        if let certificate { _ = try LocalFiles.read(certificate, limit: 1_048_576) }
        if let privateKey { try LocalFiles.validateSecretFile(privateKey) }
        if let caFile = listener?.caFile { _ = try LocalFiles.read(caFile, limit: 1_048_576) }
        return GatewayNetwork(port: port, host: host, certificateFile: certificate, privateKeyFile: privateKey,
                              allowedIPs: allowed, corporateProxyHost: proxyHost, corporateProxyPort: proxyPort,
                              caFile: listener?.caFile, adminKey: management, panel: panel)
    }
}

struct Resolved: Sendable {
    let network: GatewayNetwork
    let routes: [GatewayRoute]
    let upstreamCount: Int

    var summary: [String: JSON] {
        [
            "version": .integer(1),
            "host": .string(network.host),
            "port": .integer(Int64(network.port)),
            "tls": .bool(network.certificateFile != nil),
            "management": .bool(network.adminKey != nil),
            "panel": .bool(network.panel),
            "upstreams": .integer(Int64(upstreamCount)),
            "clients": .integer(Int64(routes.count))
        ]
    }
}
