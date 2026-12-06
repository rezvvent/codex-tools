import Domain
import Foundation

struct Change: Codable, Sendable {
    let date: Date
    let clientID: UUID?
    let enabled: Bool?
    var operation: String? = nil
    var profileID: UUID? = nil
}

struct DailyTokens: Codable, Sendable {
    let start: Date
    var input: Int
    var output: Int
}

struct HeadlessState: Codable, Sendable {
    let version = 1
    var switches: [UUID: Bool] = [:]
    var changes: [Change] = []
    var recent: [UsageSample] = []
    var daily: [UUID: DailyTokens] = [:]
    var clientSettings: [UUID: GatewayClient] = [:]
    var keyDigests: [UUID: [UInt8]] = [:]
    var routes: [UUID: ModelRouting] = [:]

    enum CodingKeys: String, CodingKey { case version, switches, changes, recent, daily, clientSettings, keyDigests, routes }

    init() {}

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .version) == version else { throw Failure.incompatible }
        switches = try fields.decode([UUID: Bool].self, forKey: .switches)
        changes = try fields.decode([Change].self, forKey: .changes)
        recent = try fields.decode([UsageSample].self, forKey: .recent)
        daily = try fields.decode([UUID: DailyTokens].self, forKey: .daily)
        clientSettings = try fields.decodeIfPresent([UUID: GatewayClient].self, forKey: .clientSettings) ?? [:]
        keyDigests = try fields.decodeIfPresent([UUID: [UInt8]].self, forKey: .keyDigests) ?? [:]
        routes = try fields.decodeIfPresent([UUID: ModelRouting].self, forKey: .routes) ?? [:]
    }

    static func read(_ destination: URL?) throws -> HeadlessState {
        guard let destination else { return HeadlessState() }
        do {
            let data = try LocalFiles.read(destination.path, limit: 16_777_216, privateFile: true)
            return try Codec.decoder().decode(Self.self, from: data)
        } catch Failure.notFound {
            return HeadlessState()
        }
    }

    func summary(now: Date = .now) -> [String: JSON] {
        let minute = now.addingTimeInterval(-60)
        let window = recent.filter { $0.date >= minute }
        let latencies = recent.compactMap(\.latencyMs).sorted()
        let statuses = Dictionary(grouping: recent.compactMap(\.status), by: String.init)
        let estimates = recent.compactMap(\.estimatedCost)
        let cost = estimates.isEmpty ? JSON.null : .number(estimates.reduce(0) { $0 + $1.usd })
        return [
            "rpm": .integer(Int64(window.count)),
            "tpm": .integer(Int64(window.reduce(0) { $0 + clamp($1.input) + clamp($1.output) })),
            "retainedRequests": .integer(Int64(recent.count)),
            "retainedInputTokens": .integer(Int64(recent.reduce(0) { $0 + clamp($1.input) })),
            "retainedOutputTokens": .integer(Int64(recent.reduce(0) { $0 + clamp($1.output) })),
            "latencyP50Ms": percentile(latencies, fraction: 0.50),
            "latencyP95Ms": percentile(latencies, fraction: 0.95),
            "statuses": .object(statuses.mapValues { .integer(Int64($0.count)) }),
            "estimatedUSD": cost,
            "pricedRequests": .integer(Int64(estimates.count))
        ]
    }

    mutating func record(_ sample: UsageSample) {
        if let index = recent.firstIndex(where: { $0.id == sample.id }) {
            guard recent[index].status == nil else { return }
            recent[index] = sample
        } else {
            recent.append(sample)
        }
        if let client = sample.clientID {
            let start = Calendar.current.startOfDay(for: sample.date)
            var tokens = daily[client] ?? DailyTokens(start: start, input: 0, output: 0)
            if tokens.start != start { tokens = DailyTokens(start: start, input: 0, output: 0) }
            tokens.input = add(tokens.input, clamp(sample.input))
            tokens.output = add(tokens.output, clamp(sample.output))
            daily[client] = tokens
        }
    }

    mutating func prune(retentionDays: Int, now: Date = .now) {
        let boundary = now.addingTimeInterval(-Double(retentionDays) * 86400)
        recent = Array(recent.filter { $0.date >= boundary }.suffix(2000))
        changes = Array(changes.filter { $0.date >= boundary }.suffix(2000))
        let day = Calendar.current.startOfDay(for: now)
        daily = daily.filter { $0.value.start >= day }
    }

    func used(_ client: UUID, since: Date) -> Int {
        guard let tokens = daily[client], tokens.start == since else { return 0 }
        return add(tokens.input, tokens.output)
    }

    private func clamp(_ value: Int?) -> Int { min(max(0, value ?? 0), 1_000_000_000) }

    private func add(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int.max : sum
    }

    private func percentile(_ values: [Int], fraction: Double) -> JSON {
        guard !values.isEmpty else { return .null }
        let index = max(0, Int((Double(values.count) * fraction).rounded(.up)) - 1)
        return .integer(Int64(values[index]))
    }
}

actor HeadlessStore {
    private let destination: URL?
    private let retentionDays: Int
    private var state: HeadlessState
    private var degraded = false

    init(destination: URL?, retentionDays: Int, initial: HeadlessState) {
        self.destination = destination
        self.retentionDays = retentionDays
        self.state = initial
    }

    func record(_ sample: UsageSample) {
        state.record(sample)
        state.prune(retentionDays: retentionDays)
        guard let destination else { return }
        do {
            try save(state, destination)
            degraded = false
        } catch {
            if !degraded { report("Telemetry state could not be written. Requests with daily budgets are paused.") }
            degraded = true
        }
    }

    func budget(_ client: UUID, since: Date) -> Int {
        degraded ? Int.max : state.used(client, since: since)
    }

    func metrics() -> [String: JSON] { state.summary() }

    func change(_ client: GatewayClient, digest: [UInt8]?) throws {
        guard let destination else { throw Failure.unsupported }
        var updated = state
        updated.switches[client.id] = client.enabled
        updated.clientSettings[client.id] = client
        if let digest { updated.keyDigests[client.id] = digest }
        let operation = digest != nil ? "rotated" : client.revoked == true ? "revoked" : "updated"
        updated.changes.append(Change(date: .now, clientID: client.id, enabled: client.enabled, operation: operation, profileID: client.profileID))
        updated.prune(retentionDays: retentionDays)
        try save(updated, destination)
        state = updated
        degraded = false
    }

    func change(_ profileID: UUID, routing: ModelRouting) throws {
        guard let destination else { throw Failure.unsupported }
        var updated = state
        updated.routes[profileID] = routing
        updated.changes.append(Change(date: .now, clientID: nil, enabled: nil, operation: "routingUpdated", profileID: profileID))
        updated.prune(retentionDays: retentionDays)
        try save(updated, destination)
        state = updated
        degraded = false
    }

    private func save(_ value: HeadlessState, _ destination: URL) throws {
        try LocalFiles.replace(Codec.encoder().encode(value), at: destination)
    }
}
