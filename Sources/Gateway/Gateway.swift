import AsyncHTTPClient
import Crypto
import Domain
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL

package struct GatewayNetwork: Sendable {
    package var host: String
    package var port: Int
    package var certificateFile: String?
    package var privateKeyFile: String?
    package var allowedIPs: [String]
    package var corporateProxyHost: String?
    package var corporateProxyPort: Int?
    package var caFile: String?
    package var adminKey: String?
    package var panel: Bool

    package init(port: Int = 8427, host: String = "127.0.0.1", certificateFile: String? = nil,
                 privateKeyFile: String? = nil, allowedIPs: [String] = [], corporateProxyHost: String? = nil,
                 corporateProxyPort: Int? = nil, caFile: String? = nil, adminKey: String? = nil, panel: Bool = false) {
        self.port = port
        self.host = host
        self.certificateFile = certificateFile
        self.privateKeyFile = privateKeyFile
        self.allowedIPs = allowedIPs
        self.corporateProxyHost = corporateProxyHost
        self.corporateProxyPort = corporateProxyPort
        self.caFile = caFile
        self.adminKey = adminKey
        self.panel = panel
    }

    var local: Bool { host == "127.0.0.1" || host == "::1" }

    func serverTLS() throws -> NIOSSLContext? {
        guard (0...65535).contains(port), (adminKey.map(Upstream.validCredential) ?? !panel) else { throw Failure.invalidInput }
        if certificateFile == nil && privateKeyFile == nil && local { return nil }
        guard let certificateFile, let privateKeyFile, local || !allowedIPs.isEmpty else { throw Failure.invalidInput }
        let certificates = try NIOSSLCertificate.fromPEMFile(certificateFile)
        let key = try NIOSSLPrivateKey(file: privateKeyFile, format: .pem)
        return try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: certificates.map { .certificate($0) }, privateKey: .privateKey(key)
        ))
    }

    func httpClient() throws -> HTTPClient {
        var config = HTTPClient.Configuration(
            redirectConfiguration: .disallow,
            timeout: .init(connect: .seconds(8), read: .seconds(25), write: .seconds(20))
        )
        if let corporateProxyHost, let corporateProxyPort {
            guard !corporateProxyHost.isEmpty, (1...65535).contains(corporateProxyPort) else { throw Failure.invalidInput }
            config.proxy = .server(host: corporateProxyHost, port: corporateProxyPort)
        } else if corporateProxyHost != nil || corporateProxyPort != nil { throw Failure.invalidInput }
        if let caFile {
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.trustRoots = .file(caFile)
            config.tlsConfiguration = tls
        }
        // Use the same TLS implementation and trust-root handling on macOS and Linux.
        return HTTPClient(eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton), configuration: config)
    }
}

private typealias Peer = NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>
private typealias Writer = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>

private actor Connections {
    var entries: [ObjectIdentifier: any Channel] = [:]
    var closed = false

    func insert(_ channel: any Channel) -> Bool {
        guard !closed, entries.count < 64 else { return false }
        entries[ObjectIdentifier(channel)] = channel
        return true
    }

    func remove(_ channel: any Channel) { entries[ObjectIdentifier(channel)] = nil }

    func stop() async {
        closed = true
        let channels = Array(entries.values)
        for channel in channels { try? await channel.close().get() }
    }
}

package actor GatewayService {
    package typealias Record = @Sendable (UsageSample) async -> Void
    package typealias SetClient = @Sendable (GatewayClient, [UInt8]?) async throws -> Void
    package typealias SetRouting = @Sendable (UUID, ModelRouting) async throws -> Void
    package typealias Metrics = @Sendable () async -> [String: JSON]
    private struct Running {
        let listener: any Channel
        let task: Task<Void, Never>
        let client: HTTPClient
        let connections: Connections
        let port: Int
    }

    private let policy: GatewayPolicy
    private var running: Running?
    private var changing = false
    private var routeRevision: UInt64 = 0
    private let record: Record
    private let recordStart: Record
    private let saveClient: SetClient?
    private let saveRouting: SetRouting?
    private let readMetrics: Metrics?

    package init(record: @escaping Record = { _ in }, recordStart: @escaping Record = { _ in },
                 budget: @escaping @Sendable (UUID, Date) async -> Int = { _, _ in 0 },
                 saveClient: SetClient? = nil, saveRouting: SetRouting? = nil, readMetrics: Metrics? = nil) {
        self.record = record
        self.recordStart = recordStart
        self.saveClient = saveClient
        self.saveRouting = saveRouting
        self.readMetrics = readMetrics
        policy = GatewayPolicy(budget: budget)
    }

    package func configure(_ routes: [GatewayRoute], revision: UInt64? = nil) async {
        let version = revision ?? (routeRevision + 1)
        guard version > routeRevision else { return }
        routeRevision = version
        await policy.update(routes, revision: version)
    }

    package func status() async -> GatewayStatus { await policy.status(running?.port) }

    package func start(_ network: GatewayNetwork) async throws -> GatewayStatus {
        if let running { return await policy.status(running.port) }
        guard !changing else { throw Failure.busy }
        changing = true
        defer { changing = false }
        let ssl = try network.serverTLS()
        let http = try network.httpClient()
        let listener: NIOAsyncChannel<Peer, Never>
        do {
            listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .serverChannelOption(.backlog, value: 64)
                .childChannelOption(.maxMessagesPerRead, value: 8)
                .bind(host: network.host, port: network.port) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        if let ssl { try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: ssl)) }
                        try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance: false)
                        return try Peer(wrappingChannelSynchronously: channel,
                                        configuration: .init(
                                            backPressureStrategy: .init(lowWatermark: 2, highWatermark: 8),
                                            inboundType: HTTPServerRequestPart.self, outboundType: HTTPServerResponsePart.self))
                    }
                }
        } catch {
            try? await http.shutdown()
            throw Failure.conflict
        }
        let port = listener.channel.localAddress?.port ?? network.port
        let connections = Connections()
        let connection = Connection(http: http, policy: policy, network: network, port: port, record: record,
                                    recordStart: recordStart, saveClient: saveClient, saveRouting: saveRouting, readMetrics: readMetrics)
        let task = Task<Void, Never> {
            try? await listener.executeThenClose { inbound in
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for try await peer in inbound {
                        if await connections.insert(peer.channel) {
                            group.addTask {
                                await connection.run(peer)
                                await connections.remove(peer.channel)
                            }
                        } else { try? await peer.channel.close().get() }
                    }
                }
            }
        }
        running = Running(listener: listener.channel, task: task, client: http, connections: connections, port: port)
        return await policy.status(port)
    }

    package func stop() async throws {
        guard !changing else { throw Failure.busy }
        guard let active = running else { return }
        changing = true
        defer { changing = false }
        running = nil
        try? await active.listener.close().get()
        await active.connections.stop()
        active.task.cancel()
        await active.task.value
        try await active.client.shutdown()
    }

    package func probe(_ upstream: Upstream, network: GatewayNetwork = GatewayNetwork()) async throws -> GatewayObservation {
        let client = try network.httpClient()
        do {
            let response = try await client.execute(upstream.request("/models"), timeout: .seconds(12))
            let status = response.status.code
            if (200..<300).contains(status) {
                _ = try? await response.body.collect(upTo: 4 * 1024 * 1024)
            }
            try await client.shutdown()
            if status == 401 { throw Failure.authentication }
            if status == 403 { throw Failure.forbidden }
            guard (200..<300).contains(status) else { throw Failure.unavailable }
            let observation = Connection.observation(response.headers)
            await policy.observe(observation, for: upstream.profileID)
            return observation
        } catch {
            try? await client.shutdown()
            throw (error as? Failure) ?? .transport
        }
    }

    package func freePort() async throws -> Int {
        let test = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let port = test.localAddress?.port
        try await test.close().get()
        guard let port else { throw Failure.unavailable }
        return port
    }
}

private struct Connection: Sendable {
    let http: HTTPClient
    let policy: GatewayPolicy
    let network: GatewayNetwork
    let port: Int
    let record: GatewayService.Record
    let recordStart: GatewayService.Record
    let saveClient: GatewayService.SetClient?
    let saveRouting: GatewayService.SetRouting?
    let readMetrics: GatewayService.Metrics?

    init(http: HTTPClient, policy: GatewayPolicy, network: GatewayNetwork, port: Int,
         record: @escaping GatewayService.Record, recordStart: @escaping GatewayService.Record,
         saveClient: GatewayService.SetClient?,
         saveRouting: GatewayService.SetRouting?, readMetrics: GatewayService.Metrics?) {
        self.http = http
        self.policy = policy
        self.network = network
        self.port = port
        self.record = record
        self.recordStart = recordStart
        self.saveClient = saveClient
        self.saveRouting = saveRouting
        self.readMetrics = readMetrics
    }

    func run(_ channel: Peer) async {
        let address = channel.channel.remoteAddress?.ipAddress
        if !network.local, !network.allowedIPs.contains(where: { GatewayRoute.address($0) == address && address != nil }) {
            try? await channel.channel.close().get()
            return
        }
        let (closed, closeNotice) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        channel.channel.closeFuture.whenComplete { _ in closeNotice.yield(()); closeNotice.finish() }
        try? await channel.executeThenClose { inbound, outbound in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await serve(inbound, outbound, peer: address) }
                group.addTask { for await _ in closed { return } }
                _ = await group.next()
                group.cancelAll()
            }
        }
    }

    private func serve(_ inbound: NIOAsyncChannelInboundStream<HTTPServerRequestPart>, _ outbound: Writer, peer: String?) async {
        do {
            let request = try await withThrowingTaskGroup(of: (HTTPRequestHead, Data).self) { tasks in
                tasks.addTask { try await receive(inbound) }
                tasks.addTask {
                    try await Task.sleep(for: .seconds(15))
                    throw APIError(code: 408, message: "Client request timed out")
                }
                defer { tasks.cancelAll() }
                guard let request = try await tasks.next() else { throw CancellationError() }
                return request
            }
            try Task.checkCancellation()
            try await route(request.0, data: request.1, peer: peer, to: outbound)
        } catch let error as APIError {
            try? await writeError(error, to: outbound)
        } catch { }
    }

    private func receive(_ inbound: NIOAsyncChannelInboundStream<HTTPServerRequestPart>) async throws -> (HTTPRequestHead, Data) {
        var head: HTTPRequestHead?
        var data = Data()
        for try await part in inbound {
            switch part {
            case .head(let value):
                guard head == nil, value.uri.utf8.count <= 512,
                      value.headers["content-length"].first.flatMap(Int.init).map({ $0 <= 8_388_608 }) ?? true else {
                    throw APIError(code: 413, message: "Request is too large")
                }
                head = value
            case .body(let bytes):
                guard data.count + bytes.readableBytes <= 8_388_608 else {
                    throw APIError(code: 413, message: "Request is too large")
                }
                data.append(contentsOf: bytes.readableBytesView)
            case .end(let trailers):
                guard let head, trailers?.isEmpty != false else { throw APIError(code: 400, message: "Unexpected HTTP framing") }
                return (head, data)
            }
        }
        throw CancellationError()
    }

    private func route(_ request: HTTPRequestHead, data: Data, peer: String?, to writer: Writer) async throws {
        guard request.uri.hasPrefix("/"), !request.uri.hasPrefix("//"),
              !request.uri.contains("%"), !request.uri.contains(".."),
              request.headers["forwarded"].isEmpty, request.headers["x-forwarded-host"].isEmpty,
              request.headers["x-forwarded-for"].isEmpty, request.headers["proxy-authorization"].isEmpty,
              request.headers["openai-organization"].isEmpty, request.headers["openai-project"].isEmpty,
              request.headers["x-upstream-url"].isEmpty, request.headers["cookie"].isEmpty else {
            throw APIError(code: 400, message: "Unexpected destination or credential headers")
        }
        if request.method == .GET, request.uri == "/health/live" || request.uri == "/health/ready" {
            let ready = await policy.status(port).authorizedClients > 0
            let status = request.uri == "/health/live" || ready ? 200 : 503
            try await write(.object(["status": .string(status == 200 ? "ok" : "unready")]), code: status, to: writer)
            return
        }
        if request.uri == "/management" || request.uri.hasPrefix("/management/") {
            try await management(request, body: data, to: writer)
            return
        }
        let key = try Self.credential(request.headers, bearerOnly: false)
        let access = try await policy.authorize(key, peer: peer)
        if request.method == .GET, request.uri == "/v1/models" {
            let profile = access.upstream.profile
            let visible = Set(access.client.models + profile.aliases.keys.filter {
                profile.aliases[$0].map(access.client.models.contains) == true
            })
            let aliases = (profile.routing?.rules ?? []).filter {
                !$0.pattern.hasSuffix("*") && $0.candidates.contains(where: access.client.models.contains)
            }.map(\.pattern)
            try await write(.object(["object": .string("list"), "data": .array(visible.union(aliases).sorted().map {
                .object(["id": .string($0), "object": .string("model"), "created": .integer(0), "owned_by": .string("switchboard")])
            })]), to: writer)
            return
        }
        guard request.method == .POST else { throw APIError(code: 404, message: "Unknown API route") }
        guard request.headers["content-type"].first?.lowercased().hasPrefix("application/json") == true else {
            throw APIError(code: 415, message: "Expected application/json")
        }
        let api = try APIRequest.parse(path: request.uri, body: data, headers: request.headers, route: access)
        if let previous = api.payload["previous_response_id"], previous != .null {
            guard request.uri == "/v1/responses", let id = previous.string, await policy.hasResponse(id, route: access) else {
                throw APIError(code: 403, message: "The previous response is not available in this client scope")
            }
        }
        try await policy.begin(access, peer: peer)
        await relay(api, access: access, key: key, peer: peer, to: writer)
        await policy.finish(access)
    }

    private func relay(_ api: APIRequest, access: GatewayRoute, key: String, peer: String?, to writer: Writer) async {
        let requestID = UUID()
        let date = Date()
        let start = ContinuousClock.now
        var sample = UsageSample(id: requestID, date: date, source: .gateway, profileID: access.upstream.profileID,
                                 clientID: access.client.id, model: api.model)
        var status = 502
        var metrics = ResponseMetrics()
        var sent = false
        do {
            let upstream = try access.upstream.request(api.suffix, body: api.payload, streaming: api.stream,
                                                       providerHeaders: api.providerHeaders)
            let response = try await http.execute(upstream, timeout: .seconds(600))
            status = Int(response.status.code)
            let limits = Self.observation(response.headers)
            if limits.requestsPerMinuteLimit != nil || limits.tokensPerMinuteLimit != nil {
                await policy.observe(limits, for: access.upstream.profileID)
            }
            if !(200..<300).contains(status) {
                let errorStatus = (400...599).contains(status) ? status : 502
                let retry = response.headers["retry-after"].first
                try await writeError(APIError(code: errorStatus, message: "Upstream returned HTTP " + String(status)),
                                     to: writer, retryHeader: retry, requestID: requestID)
                sent = true
            } else {
                let type = api.stream ? "text/event-stream" : "application/json"
                guard response.headers["content-type"].first?.lowercased().hasPrefix(type) == true else {
                    throw APIError(code: 502, message: "Unexpected upstream response format")
                }
                var iterator = response.body.makeAsyncIterator()
                var next = try await iterator.next()
                if next != nil {
                    sample.firstOutputMs = Self.milliseconds(start.duration(to: .now))
                    await recordStart(sample)
                }
                var headers = HTTPHeaders([("content-type", type), ("cache-control", "no-store"),
                                           ("transfer-encoding", "chunked"), ("connection", "close"),
                                           ("x-switchboard-request-id", requestID.uuidString)])
                for name in Self.rateHeaders {
                    if let numeric = response.headers[name].first.flatMap(Int.init), numeric >= 0 {
                        headers.add(name: name, value: String(numeric))
                    }
                }
                try await writer.write(.head(HTTPResponseHead(version: .http1_1, status: .init(statusCode: status), headers: headers)))
                sent = true
                var redactor = SecretRedactor([key, access.upstream.key])
                while let chunk = next {
                    try Task.checkCancellation()
                    guard await policy.stillAuthorized(access, peer: peer) else { throw CancellationError() }
                    let data = Data(chunk.readableBytesView)
                    let clean = redactor.accept(data)
                    metrics.add(clean, stream: api.stream)
                    if !clean.isEmpty { try await writer.write(.body(.byteBuffer(ByteBuffer(bytes: clean)))) }
                    next = try await iterator.next()
                }
                let tail = redactor.accept(Data(), final: true)
                metrics.add(tail, stream: api.stream)
                metrics.finish(stream: api.stream)
                if !tail.isEmpty { try await writer.write(.body(.byteBuffer(ByteBuffer(bytes: tail)))) }
                try await writer.write(.end(nil))
                if let id = metrics.responseID { await policy.remember(id, route: access) }
            }
        } catch is CancellationError {
            status = 499
            sample.transportOutcome = .disconnected
        } catch let error as APIError {
            status = error.code
            if !sent { try? await writeError(error, to: writer, requestID: requestID) }
        } catch {
            if Task.isCancelled {
                status = 499
                sample.transportOutcome = .disconnected
            } else {
                let kind = error as? HTTPClientError
                sample.transportOutcome = switch kind {
                case .connectTimeout: .connectTimeout
                case .readTimeout: sample.firstOutputMs == nil ? .firstContentTimeout : .streamIdleTimeout
                case .writeTimeout: .writeTimeout
                case .deadlineExceeded: .requestDeadline
                default: nil
                }
                status = sample.transportOutcome == nil ? 502 : 504
                if !sent {
                    let basic = sample.transportOutcome?.rawValue ?? "upstreamConnectionFailed"
                    try? await writeError(APIError(code: status, message: basic), to: writer, requestID: requestID)
                }
            }
        }
        sample.latencyMs = Self.milliseconds(start.duration(to: .now))
        sample.status = status
        sample.input = metrics.input
        sample.output = metrics.output
        sample.estimatedCost = access.upstream.profile.routing?.prices[api.model]?.estimate(input: metrics.input, output: metrics.output)
        await record(sample)
    }

    private static func milliseconds(_ elapsed: Duration) -> Int {
        Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func management(_ request: HTTPRequestHead, body: Data, to writer: Writer) async throws {
        guard let admin = network.adminKey else { throw APIError(code: 404, message: "Management API is disabled") }
        if request.uri == "/management", request.method == .GET, network.panel {
            let html = """
                <!doctype html><meta charset="utf-8"><title>Switchboard Gateway</title>
                <meta name="viewport" content="width=device-width, initial-scale=1">
                <h1>Switchboard Gateway</h1><label>Management key <input id="key" type="password"></label>
                <button id="read">Read status</button><pre id="result"></pre>
                <script>
                document.getElementById('read').onclick = async () => {
                  const input = document.getElementById('key');
                  const headers = {authorization: 'Bearer ' + input.value}; input.value = '';
                  const response = await fetch('/management/v1/status', {headers, cache: 'no-store'});
                  document.getElementById('result').textContent = await response.text();
                };</script>
                """
            try await writeBytes(Data(html.utf8), type: "text/html; charset=utf-8", code: 200, to: writer)
            return
        }
        let key = try Self.credential(request.headers, bearerOnly: true)
        guard GatewayPolicy.same(Array(SHA256.hash(data: Data(key.utf8))), Array(SHA256.hash(data: Data(admin.utf8)))) else {
            throw APIError(code: 401, message: "Invalid management credential")
        }
        switch (request.method, request.uri) {
        case (.GET, "/management/v1/status"):
            try await write(JSON.encode(await policy.status(port)), to: writer)
        case (.GET, "/management/v1/clients"):
            try await write(JSON.encode(await policy.clients()), to: writer)
        case (.GET, "/management/v1/config"):
            try await write(.object(["port": .integer(Int64(port)), "tls": .bool(network.certificateFile != nil),
                                     "allowedNetworksConfigured": .bool(!network.allowedIPs.isEmpty)]), to: writer)
        case (.POST, "/management/v1/config/check"):
            let status = await policy.status(port)
            try await write(.object(["version": .integer(1), "activeClients": .integer(Int64(status.authorizedClients)),
                                     "settingsLoaded": .bool(true)]), to: writer)
        case (.GET, "/management/v1/metrics"):
            guard let readMetrics else { throw APIError(code: 404, message: "Persistent metrics are unavailable") }
            try await write(.object(await readMetrics()), to: writer)
        case (.GET, "/management/v1/rules"):
            try await write(JSON.encode(await policy.rules()), to: writer)
        case (.PUT, _) where request.uri.hasPrefix("/management/v1/rules/"):
            guard let saveRouting, let provider = UUID(uuidString: String(request.uri.dropFirst("/management/v1/rules/".count))),
                  let routing = try? Codec.decoder().decode(ModelRouting.self, from: body) else {
                throw APIError(code: 400, message: "Invalid routing configuration")
            }
            do { try await policy.updateRule(provider, routing, save: saveRouting) }
            catch Failure.invalidInput { throw APIError(code: 400, message: "Routing configuration failed validation") }
            catch let failure as APIError { throw failure }
            catch { throw APIError(code: 500, message: "Routing configuration could not be saved") }
            try await write(JSON.encode(routing), to: writer)
        case (.PATCH, _) where request.uri.hasPrefix("/management/v1/clients/"),
             (.DELETE, _) where request.uri.hasPrefix("/management/v1/clients/"),
             (.POST, _) where request.uri.hasPrefix("/management/v1/clients/") && request.uri.hasSuffix("/rotate"):
            let tail = String(request.uri.dropFirst("/management/v1/clients/".count))
            let id = request.method == .POST ? String(tail.dropLast("/rotate".count)) : tail
            guard let saveClient, let uuid = UUID(uuidString: id) else {
                throw APIError(code: 400, message: "Client updates are unavailable")
            }
            let change: GatewayPolicy.Change
            switch request.method {
            case .DELETE: change = .revoke
            case .POST:
                guard let payload = try? Codec.decoder().decode(JSON.self, from: body),
                      let next = payload["key"].string, next != admin else {
                    throw APIError(code: 400, message: "Provide a distinct replacement inference key")
                }
                change = .rotate(next)
            default:
                guard let payload = try? Codec.decoder().decode(JSON.self, from: body) else {
                    throw APIError(code: 400, message: "Invalid client settings")
                }
                change = .update(payload)
            }
            do { try await write(JSON.encode(await policy.changeClient(uuid, change, save: saveClient)), to: writer) }
            catch let failure as APIError { throw failure }
            catch Failure.conflict { throw APIError(code: 409, message: "Client key or configuration conflicts") }
            catch Failure.invalidInput { throw APIError(code: 400, message: "Client configuration failed validation") }
            catch is DecodingError { throw APIError(code: 400, message: "Invalid client settings") }
            catch { throw APIError(code: 500, message: "Client settings could not be saved") }
        default: throw APIError(code: 404, message: "Unknown management route")
        }
    }

    private static let rateHeaders = ["x-ratelimit-limit-requests", "x-ratelimit-limit-tokens",
                                      "x-ratelimit-remaining-requests", "x-ratelimit-remaining-tokens"]

    static func observation(_ headers: HTTPHeaders) -> GatewayObservation {
        let values = rateHeaders.map { headers[$0].first.flatMap(Int.init) }
        return GatewayObservation(requestsPerMinuteLimit: values[0], tokensPerMinuteLimit: values[1],
                                  remainingRequests: values[2], remainingTokens: values[3])
    }

    private static func credential(_ headers: HTTPHeaders, bearerOnly: Bool) throws -> String {
        var tokens: [String] = []
        for field in headers["authorization"] {
            guard field.lowercased().hasPrefix("bearer ") else { throw APIError(code: 401, message: "Expected Bearer authorization") }
            tokens.append(String(field.dropFirst(7)))
        }
        if !bearerOnly { tokens += headers["x-api-key"] + headers["x-goog-api-key"] }
        guard tokens.count == 1, let key = tokens.first, Upstream.validCredential(key) else {
            throw APIError(code: 401, message: "Supply one gateway credential")
        }
        return key
    }

    private func writeError(_ error: APIError, to writer: Writer, retryHeader: String? = nil, requestID: UUID? = nil) async throws {
        let safeRetry = retryHeader.flatMap { value in
            if let seconds = Int(value), seconds >= 0 { return String(seconds) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            return formatter.date(from: value).map { formatter.string(from: $0) }
        }
        let retry = error.retryAfter.map(String.init) ?? safeRetry
        var headers = retry.map { [("retry-after", $0)] } ?? []
        if let requestID { headers.append(("x-switchboard-request-id", requestID.uuidString)) }
        try await write(.object(["error": .object(["message": .string(error.message), "type": .string("switchboard_error")])]),
                        code: error.code, headers: headers, to: writer)
    }

    private func write(_ value: JSON, code: Int = 200, headers: [(String, String)] = [], to writer: Writer) async throws {
        try await writeBytes(Codec.encoder().encode(value), type: "application/json", code: code, headers: headers, to: writer)
    }

    private func writeBytes(_ data: Data, type: String, code: Int, headers: [(String, String)] = [], to writer: Writer) async throws {
        let fields = HTTPHeaders([("content-type", type), ("content-length", String(data.count)),
                                 ("cache-control", "no-store"), ("connection", "close")] + headers)
        try await writer.write(.head(HTTPResponseHead(version: .http1_1, status: .init(statusCode: code), headers: fields)))
        try await writer.write(.body(.byteBuffer(ByteBuffer(bytes: data))))
        try await writer.write(.end(nil))
    }
}
