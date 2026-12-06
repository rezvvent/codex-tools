import CodexRuntime
import Domain
import Foundation
import ProfileService
import Storage

package struct QuotaNotice: Sendable {
    package enum Kind: String, Sendable { case warning, blocked, recovered, signIn, switched }
    package let profile: String
    package let kind: Kind
    package let profileID: UUID
    package let resetsAt: Date?

    package init(profile: Profile, kind: Kind, resetsAt: Date? = nil) {
        self.profile = profile.name
        self.kind = kind
        profileID = profile.id
        self.resetsAt = resetsAt
    }
}

private actor PollSlots {
    private var running = 0
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var order: [UUID] = []

    func acquire() async throws {
        if running < 3 { running += 1; return }
        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                waiters[id] = reply
                order.append(id)
            }
        } onCancel: { Task { await self.cancel(id) } }
        if !granted { throw CancellationError() }
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(returning: false)
        order.removeAll { $0 == id }
    }

    func release() {
        while let id = order.first {
            order.removeFirst()
            if let next = waiters.removeValue(forKey: id) { next.resume(returning: true); return }
        }
        running -= 1
    }
}

package actor QuotaMonitor {
    package typealias Outcome = @Sendable (QuotaSnapshot) async -> Void
    package typealias Notice = @Sendable (QuotaNotice) async -> Void

    private let store: Store
    private let paths: WorkspacePaths
    private let profiles: Profiles
    private let runtimes: RuntimePool
    private let slots = PollSlots()
    private var inFlight: [UUID: Task<QuotaSnapshot, Error>] = [:]
    private var scheduledRefreshes: [UUID: Task<Void, Never>] = [:]
    private var lastAttempt: [UUID: Date] = [:]
    private var nextPoll: [UUID: Date] = [:]
    private var mutating: Set<UUID> = []
    private var outcome: Outcome?
    private var notice: Notice?
    private var stopped = false

    package init(store: Store, paths: WorkspacePaths, profiles: Profiles, runtimes: RuntimePool) {
        self.store = store
        self.paths = paths
        self.profiles = profiles
        self.runtimes = runtimes
    }

    package func connect(outcome: @escaping Outcome, notice: @escaping Notice) {
        self.outcome = outcome
        self.notice = notice
    }

    package func activeIDs() -> Set<UUID> { Set(inFlight.keys).union(mutating) }

    package func watchedIDs() -> Set<UUID> {
        let selected = [Target.embedded, .cli].compactMap { try? store.selection($0).profileID }
        return Set(selected.filter { monitoredProfile($0) != nil })
    }

    package func refresh(_ id: UUID) async throws -> QuotaSnapshot {
        guard !stopped else { throw Failure.cancelled }
        if let task = inFlight[id] { return try await task.value }
        let task = Task {
            try await slots.acquire()
            do {
                try Task.checkCancellation()
                let result = try await read(id)
                await slots.release()
                return result
            } catch {
                await slots.release()
                throw error
            }
        }
        inFlight[id] = task
        defer { inFlight[id] = nil }
        return try await task.value
    }

    private func read(_ id: UUID) async throws -> QuotaSnapshot {
        let began = Date()
        lastAttempt[id] = began
        let lease = try FileLease(paths.activityLock(id), shared: true)
        defer { withExtendedLifetime(lease) {} }
        let original = try store.profile(id)
        guard original.kind == .chatGPT, original.authorization == .connected, !original.archived else {
            throw Failure.authentication
        }
        let settings = try store.settings()
        var observedByServer = false
        do {
            let server = try await runtimes.server(for: id, settings: settings)
            var identity = try await profiles.account(server)
            observedByServer = true
            let metrics: JSON
            do { metrics = try await server.request("account/rateLimits/read") }
            catch Failure.authentication {
                identity = try await profiles.account(server, refresh: true)
                metrics = try await server.request("account/rateLimits/read")
            }
            guard !stopped, var current = try? store.profile(id), current.scope == original.scope,
                  current.authorization == .connected else { throw Failure.conflict }
            let scope = metrics["accountId"].string
            identity.accountID = scope ?? current.identity?.accountID
            guard let bound = current.identity, bound.matches(identity) else { throw Failure.authentication }
            if bound.accountID != nil, let scope, scope != bound.accountID { throw Failure.authentication }
            current.availability = .ready
            current.problem = nil
            try store.save(current)
            let previous = try store.confirmedSnapshot(for: current)
            let snapshot = QuotaSnapshot.decode(from: metrics, profile: current, source: .read)
            try store.snapshot(snapshot)
            let pointer = try store.selection(.embedded)
            let activeCLI = try store.selection(.cli)
            let interval: TimeInterval = pointer.profileID == id || activeCLI.profileID == id ? 60 : 180
            nextPoll[id] = .now.addingTimeInterval(interval + Double.random(in: 0...10))
            await outcome?(snapshot)
            await notify(profile: current, current: snapshot, previous: previous, settings: settings)
            return snapshot
        } catch {
            nextPoll[id] = .now.addingTimeInterval(60 + Double.random(in: 0...20))
            let failure = error as? Failure ?? .unavailable
            if ![.conflict, .busy, .cancelled].contains(failure),
               var profile = try? store.profile(id), profile.scope == original.scope, profile.authorization == .connected {
                profile.problem = failure
                if failure == .authentication {
                    profile.authorization = .needsLogin
                    await send(profile: profile, kind: .signIn, dedupe: "signin:" + id.uuidString,
                               settings: settings, reset: nil)
                } else {
                    profile.availability = failure == .forbidden && observedByServer ? .denied : .offline
                }
                try? store.save(profile)
                if (try? store.lastSnapshot(for: profile)) == nil {
                    let snapshot = QuotaSnapshot(profileID: id, scope: profile.scope ?? "unverified",
                                                 source: .read, pools: [], confirmed: false,
                                                 issue: failure == .unsupported ? .unsupported : .requestFailed)
                    try? store.snapshot(snapshot)
                }
            }
            throw error
        }
    }

    package func handle(_ id: UUID, _ event: RuntimeEvent) async {
        guard event.method == "account/rateLimits/updated" || event.method == "turn/completed",
              !(await profiles.activeIDs()).contains(id),
              await runtimes.current(id, generation: event.generation) != nil,
              let profile = monitoredProfile(id) else { return }
        if event.method == "turn/completed" {
            scheduleRefresh(id, minimumInterval: 8)
            return
        }
        guard inFlight[id] == nil, !mutating.contains(id),
              event.params["accountId"].string.map({ $0 == profile.identity?.accountID }) != false else { return }
        let update = QuotaSnapshot.decode(from: event.params, profile: profile, source: .notification)
        guard !update.pools.isEmpty else { return }
        let previous = try? store.lastSnapshot(for: profile)
        let cachedPools = previous?.isFresh(at: update.capturedAt) == true ? previous?.pools ?? [] : []
        let changed = Set(update.pools.map(\.id))
        let entries = event.params["rateLimitsByLimitId"].object ?? [:]
        let updatedPools = update.pools.map { pool in
            guard let cached = cachedPools.first(where: { $0.id == pool.id }),
                  let fields = (entries[pool.id] ?? event.params["rateLimits"]).object else { return pool }
            var combined = pool
            combined.windows += cached.windows.filter { fields[$0.id.rawValue] == nil }
            combined.windows.sort { $0.id == .primary && $1.id == .secondary }
            if fields["limitName"] == nil { combined.name = cached.name }
            return combined
        }
        let pools = (updatedPools + cachedPools.filter { !changed.contains($0.id) }).sorted { $0.id < $1.id }
        let snapshot = QuotaSnapshot(profileID: id, scope: update.scope, capturedAt: update.capturedAt,
                                     source: .notification, pools: pools, confirmed: false, issue: update.issue)
        if pools != previous?.pools || previous?.isFresh(at: update.capturedAt) != true {
            try? store.snapshot(snapshot)
        }
        if update.pools.contains(where: \.knownBlock) { scheduleRefresh(id, minimumInterval: 30) }
    }

    private func monitoredProfile(_ id: UUID) -> Profile? {
        guard !stopped, (try? store.settings().monitor) == true,
              let profile = try? store.profile(id), profile.kind == .chatGPT, profile.monitoring,
              profile.eligibleForWork else { return nil }
        return profile
    }

    private func scheduleRefresh(_ id: UUID, minimumInterval: TimeInterval) {
        guard scheduledRefreshes[id] == nil else { return }
        let elapsed = Date.now.timeIntervalSince(lastAttempt[id] ?? .distantPast)
        scheduledRefreshes[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, minimumInterval - elapsed)))
            guard !Task.isCancelled else { return }
            await self?.refreshAfterEvent(id)
        }
    }

    private func refreshAfterEvent(_ id: UUID) async {
        scheduledRefreshes[id] = nil
        guard monitoredProfile(id) != nil else { return }
        if let current = inFlight[id] { _ = try? await current.value }
        guard monitoredProfile(id) != nil else { return }
        _ = try? await refresh(id)
    }

    package func tick(force: Bool = false) async {
        guard !stopped, let settings = try? store.settings(), settings.monitor,
              let view = try? store.view() else { return }
        let now = Date()
        var eligible = view.profiles.filter { profile in
            guard profile.monitoring, profile.kind == .chatGPT, !profile.archived, profile.authorization == .connected,
                  inFlight[profile.id] == nil else { return false }
            let last = lastAttempt[profile.id]
            if force && last.map({ now.timeIntervalSince($0) > 20 }) != false { return true }
            let reset = view.snapshots[profile.id]?.windows.compactMap(\.resetsAt).filter { $0 <= now }.max()
            if let reset, reset > (last ?? .distantPast) { return true }
            return now >= (nextPoll[profile.id] ?? .distantPast)
        }
        let current = view.targets[Target.embedded.rawValue]?.profileID
        eligible.sort {
            if ($0.id == current) != ($1.id == current) { return $0.id == current }
            return $0.id.uuidString < $1.id.uuidString
        }
        await withTaskGroup(of: Void.self) { group in
            var iterator = eligible.makeIterator()
            for _ in 0..<3 {
                if let profile = iterator.next() { group.addTask { _ = try? await self.refresh(profile.id) } }
            }
            for await _ in group {
                if !stopped, let profile = iterator.next() { group.addTask { _ = try? await self.refresh(profile.id) } }
            }
        }
    }

    private func notify(profile: Profile, current: QuotaSnapshot, previous: QuotaSnapshot?, settings: Settings) async {
        let state = current.state(threshold: settings.warningPercent)
        if current.recovered(at: .now), previous?.ordinaryUsageAllowed == false ||
            previous?.pools.contains(where: \.knownBlock) == true {
            await send(profile: profile, kind: .recovered, dedupe: "recovery:" + (previous?.id.uuidString ?? ""),
                       settings: settings, reset: nil)
        }
        guard state == .warning || state == .exhausted else { return }
        for pool in current.pools {
            let verifiedBlock = current.verifiedBlock(in: pool, at: .now)
            for window in pool.windows where window.visibleUsed >= Double(settings.warningPercent) || verifiedBlock {
                let key = [profile.id.uuidString, current.scope, pool.id, window.id.rawValue,
                           window.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "undated",
                           verifiedBlock ? "blocked" : String(settings.warningPercent)].joined(separator: "|")
                await send(profile: profile, kind: verifiedBlock ? .blocked : .warning, dedupe: key,
                           settings: settings, reset: window.resetsAt)
            }
        }
    }

    private func send(profile: Profile, kind: QuotaNotice.Kind, dedupe: String, settings: Settings, reset: Date?) async {
        guard settings.notifications, !settings.quietHours.contains(Calendar.current.component(.hour, from: .now)),
              (try? store.firstNotice(dedupe)) == true else { return }
        await notice?(QuotaNotice(profile: profile, kind: kind, resetsAt: reset))
    }

    package func consumeReset(_ id: UUID) async throws -> String {
        guard mutating.insert(id).inserted else { throw Failure.busy }
        defer { mutating.remove(id) }
        let lease = try FileLease(paths.activityLock(id), shared: true)
        defer { withExtendedLifetime(lease) {} }
        let (profile, server) = try await profiles.ready(id, fresh: true)
        guard let scope = profile.scope, profile.identity?.accountID != nil,
              server.contract.supports("account/rateLimitResetCredit/consume") else { throw Failure.unsupported }
        let operation = "reset:" + id.uuidString + ":" + scope
        let key: String
        if let pending = try store.pendingOperationKey(operation) {
            key = pending
        } else {
            guard try store.confirmedSnapshot(for: profile)?.resetCredits ?? 0 > 0 else { throw Failure.unavailable }
            key = try store.operationKey(operation)
        }
        let result = try await server.request("account/rateLimitResetCredit/consume", ["idempotencyKey": .string(key)])
        guard let code = result["outcome"].string, ["reset", "alreadyRedeemed", "nothingToReset", "noCredit"].contains(code) else {
            throw Failure.incompatible
        }
        try store.finishOperation(operation)
        _ = try? await refresh(id)
        return code
    }

    package func nudgeOwner(_ id: UUID, usageLimit: Bool = false) async throws -> String {
        let lease = try FileLease(paths.activityLock(id), shared: true)
        defer { withExtendedLifetime(lease) {} }
        let (profile, server) = try await profiles.ready(id, fresh: true)
        guard profile.identity?.accountID != nil, server.contract.supports("account/sendAddCreditsNudgeEmail") else {
            throw Failure.unsupported
        }
        let result = try await server.request("account/sendAddCreditsNudgeEmail", ["creditType": .string(usageLimit ? "usage_limit" : "credits")])
        guard let status = result["status"].string, ["sent", "cooldown_active"].contains(status) else { throw Failure.incompatible }
        return status
    }

    package func stop() async {
        stopped = true
        for task in scheduledRefreshes.values { task.cancel() }
        scheduledRefreshes.removeAll()
        let tasks = Array(inFlight.values)
        tasks.forEach { $0.cancel() }
        for task in tasks { _ = try? await task.value }
    }
}
