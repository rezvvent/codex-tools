import Domain
import Foundation
import Storage

package actor RuntimePool {
    package typealias Receiver = @Sendable (UUID, RuntimeEvent) async -> Void
    package typealias Disconnected = @Sendable (UUID, UUID) async -> Void

    private struct Entry {
        let server: AppServer
        let binary: String
        let experimental: Bool
        let listener: Task<Void, Never>
        var touched: Date
    }

    private let paths: WorkspacePaths
    private let catalog = RuntimeCatalog()
    private var entries: [UUID: Entry] = [:]
    private var starting: [UUID: Task<AppServer, Error>] = [:]
    private var receiver: Receiver?
    private var disconnected: Disconnected?
    private var stopping = false
    private var discovered: [String: (RuntimeBinary, ContinuousClock.Instant)] = [:]
    private var discovering: [String: Task<RuntimeBinary, Error>] = [:]
    private let testBinary: RuntimeBinary?

    package init(paths: WorkspacePaths, testBinary: RuntimeBinary? = nil) {
        self.paths = paths
        self.testBinary = testBinary
    }

    package func connect(receiver: @escaping Receiver, disconnected: @escaping Disconnected) {
        self.receiver = receiver
        self.disconnected = disconnected
    }

    package func binary(settings: Settings) async throws -> RuntimeBinary {
        if let testBinary { return testBinary }
        let key = settings.executable ?? ""
        if let (cached, expires) = discovered[key], ContinuousClock.now < expires { return cached }
        if let pending = discovering[key] { return try await pending.value }
        let requested = settings.executable
        let discovery = Task { try await RuntimeDiscovery.locate(explicit: requested) }
        discovering[key] = discovery
        defer { discovering[key] = nil }
        let result = try await discovery.value
        discovered = [key: (result, ContinuousClock.now.advanced(by: .seconds(15)))]
        return result
    }

    package func capabilities(for binary: RuntimeBinary, experimental: Bool) async throws -> Contract {
        try await catalog.contract(for: binary, experimental: experimental)
    }

    package func spec(for profileID: UUID, settings: Settings) async throws -> RuntimeSpec {
        try await RuntimeSpec(binary: binary(settings: settings), paths: paths, profileID: profileID)
    }

    package func server(for profileID: UUID, settings: Settings) async throws -> AppServer {
        guard !stopping else { throw Failure.cancelled }
        if let inFlight = starting[profileID] { return try await inFlight.value }
        let selected = try await binary(settings: settings)
        guard !stopping else { throw Failure.cancelled }
        if let inFlight = starting[profileID] { return try await inFlight.value }
        if var current = entries[profileID] {
            let alive = await current.server.alive
            guard !stopping else { throw Failure.cancelled }
            if let inFlight = starting[profileID] { return try await inFlight.value }
            if entries[profileID]?.server.generation == current.server.generation {
                if alive {
                    guard current.binary == selected.path, current.experimental == settings.experimentalWorkspaces else {
                        throw Failure.conflict
                    }
                    current.touched = .now
                    entries[profileID] = current
                    return current.server
                }
                entries.removeValue(forKey: profileID)
            }
        }
        guard entries.count + starting.count < 20 else { throw Failure.busy }
        let paths = paths
        let catalog = catalog
        let experimental = settings.experimentalWorkspaces
        let creation = Task {
            let contract = try await catalog.contract(for: selected, experimental: experimental)
            try Task.checkCancellation()
            let server = AppServer(spec: try RuntimeSpec(binary: selected, paths: paths, profileID: profileID), contract: contract)
            do {
                try await server.start()
                try Task.checkCancellation()
            } catch {
                await server.stop()
                throw error
            }
            guard !stopping else { await server.stop(); throw Failure.cancelled }
            let listener = Task { [weak self] in
                for await event in server.events {
                    guard !Task.isCancelled else { break }
                    await self?.deliver(profileID, event)
                }
                await self?.finish(profileID, generation: server.generation)
            }
            entries[profileID] = Entry(server: server, binary: selected.path, experimental: experimental, listener: listener, touched: .now)
            return server
        }
        starting[profileID] = creation
        defer { starting[profileID] = nil }
        return try await creation.value
    }

    private func deliver(_ id: UUID, _ event: RuntimeEvent) async {
        guard entries[id]?.server.generation == event.generation else { return }
        await receiver?(id, event)
    }

    private func finish(_ id: UUID, generation: UUID) async {
        guard entries[id]?.server.generation == generation else { return }
        entries[id] = nil
        await disconnected?(id, generation)
    }

    package func current(_ id: UUID, generation: UUID? = nil) -> AppServer? {
        guard var entry = entries[id], generation == nil || generation == entry.server.generation else { return nil }
        entry.touched = .now
        entries[id] = entry
        return entry.server
    }

    package func discard(_ id: UUID) async {
        if let launch = starting[id] {
            launch.cancel()
            _ = try? await launch.value
        }
        if let entry = entries[id] {
            await entry.server.stop()
        }
    }

    package func evictIdle(excluding active: Set<UUID>, idleFor seconds: TimeInterval = 45) async {
        let now = Date()
        let idle = entries.filter { !active.contains($0.key) && now.timeIntervalSince($0.value.touched) > seconds }
        for (id, entry) in idle where entries[id]?.server.generation == entry.server.generation {
            await entry.server.stop()
        }
    }

    package func stop() async {
        stopping = true
        let launches = Array(starting.values)
        launches.forEach { $0.cancel() }
        for launch in launches { _ = try? await launch.value }
        let snapshot = Array(entries.values)
        for entry in snapshot { await entry.server.stop() }
    }
}
