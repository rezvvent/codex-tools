import Foundation

package struct QuotaWindow: Codable, Equatable, Identifiable, Sendable {
    package enum Slot: String, Codable, CaseIterable, Sendable { case primary, secondary }
    package let id: Slot
    package let used: Double
    package let minutes: Int?
    package let resetsAt: Date?

    package init(_ id: Slot, used: Double, minutes: Int? = nil, resetsAt: Date? = nil) {
        self.id = id
        self.used = used
        self.minutes = minutes
        self.resetsAt = resetsAt
    }

    package var visibleUsed: Double { min(max(used, 0), 100) }
}

package struct QuotaPool: Codable, Equatable, Identifiable, Sendable {
    package let id: String
    package var name: String
    package var windows: [QuotaWindow]
    package var reached: String?
    package var hasCredits: Bool?
    package var unlimited: Bool?
    package var creditBalance: String?
    package var spendControlReached: Bool?
    package var modelSlug: String?

    package init(id: String, name: String, windows: [QuotaWindow], reached: String? = nil,
                 hasCredits: Bool? = nil, unlimited: Bool? = nil, creditBalance: String? = nil,
                 spendControlReached: Bool? = nil, modelSlug: String? = nil) {
        self.id = id
        self.name = name
        self.windows = windows
        self.reached = reached
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.creditBalance = creditBalance
        self.spendControlReached = spendControlReached
        self.modelSlug = modelSlug
    }

    package var knownBlock: Bool {
        guard hasCredits != true, unlimited != true else { return false }
        return spendControlReached == true || Self.reasons.contains(reached ?? "")
    }

    package var unknownReason: Bool { reached.map { !Self.reasons.contains($0) } ?? false }

    private static let reasons: Set<String> = [
        "rate_limit_reached", "workspace_owner_credits_depleted", "workspace_member_credits_depleted",
        "workspace_owner_usage_limit_reached", "workspace_member_usage_limit_reached"
    ]
}

package struct QuotaSnapshot: Codable, Equatable, Identifiable, Sendable {
    package enum Source: String, Codable, Sendable { case read, notification, demonstration }
    package enum State: String, Codable, Sendable { case available, warning, exhausted, awaiting, stale, unavailable }
    package enum Issue: String, Codable, Sendable { case empty, requestFailed, unsupported, missingWindow, unknownSignal, unverified }
    package let id: UUID
    package let profileID: UUID
    package let scope: String
    package let capturedAt: Date
    package let source: Source
    package let pools: [QuotaPool]
    package var confirmed: Bool
    package var ordinaryUsageAllowed: Bool?
    package var resetCredits: Int?
    package var issue: Issue?

    package init(id: UUID = UUID(), profileID: UUID, scope: String, capturedAt: Date = .now,
                 source: Source, pools: [QuotaPool], confirmed: Bool, ordinaryUsageAllowed: Bool? = nil,
                 resetCredits: Int? = nil, issue: Issue? = nil) {
        self.id = id
        self.profileID = profileID
        self.scope = scope
        self.capturedAt = capturedAt
        self.source = source
        self.pools = pools
        self.confirmed = confirmed
        self.ordinaryUsageAllowed = ordinaryUsageAllowed
        self.resetCredits = resetCredits
        self.issue = issue
    }

    package var windows: [QuotaWindow] { pools.flatMap(\.windows) }

    package func isFresh(at now: Date, maxAge: TimeInterval = 20 * 60) -> Bool {
        let age = now.timeIntervalSince(capturedAt)
        return age >= 0 && age <= maxAge && !windows.contains { ($0.resetsAt ?? .distantFuture) <= now }
    }

    package func state(at now: Date = .now, threshold: Int = 80) -> State {
        guard !pools.isEmpty else { return .unavailable }
        if windows.contains(where: { ($0.resetsAt ?? .distantFuture) <= now }) { return .awaiting }
        guard isFresh(at: now) else { return .stale }
        if ordinaryUsageAllowed == false || pools.contains(where: { $0.knownBlock && ordinaryUsageAllowed != true }) {
            return .exhausted
        }
        if windows.contains(where: { $0.visibleUsed >= 100 }) && ordinaryUsageAllowed != true { return .exhausted }
        if issue == .empty || issue == .unsupported || pools.contains(where: \.unknownReason) { return .unavailable }
        if windows.contains(where: { $0.visibleUsed >= Double(threshold) }) { return .warning }
        return windows.isEmpty ? .unavailable : .available
    }

    package func verifiedBlock(in pool: QuotaPool, at now: Date) -> Bool {
        confirmed && source != .notification && isFresh(at: now) && ordinaryUsageAllowed != true &&
            pool.hasCredits != true && pool.unlimited != true &&
            (pool.knownBlock || (ordinaryUsageAllowed == false && pool.id == "codex"))
    }

    package func recovered(at now: Date) -> Bool {
        confirmed && source != .notification && ordinaryUsageAllowed == true && isFresh(at: now)
    }

    package static func decode(from result: JSON, profile: Profile, source: Source, at date: Date = .now) -> Self {
        var entries = result["rateLimitsByLimitId"].object ?? [:]
        let legacy = result["rateLimits"]
        if let fields = legacy.object, !fields.isEmpty {
            let id = legacy["limitId"].string ?? "codex"
            if entries[id] == nil { entries[id] = legacy }
        }
        let pools = entries.keys.sorted().compactMap { key -> QuotaPool? in
            guard let entry = entries[key], let fields = entry.object, !fields.isEmpty else { return nil }
            let windows = QuotaWindow.Slot.allCases.compactMap { slot -> QuotaWindow? in
                let field = entry[slot.rawValue]
                guard let used = field["usedPercent"].double, used.isFinite else { return nil }
                let reset = field["resetsAt"].double.flatMap { value in
                    value.isFinite && (1...253_402_300_799).contains(value) ? Date(timeIntervalSince1970: value) : nil
                }
                let duration = field["windowDurationMins"].int.flatMap { $0 > 0 ? $0 : nil }
                return QuotaWindow(slot, used: used, minutes: duration, resetsAt: reset)
            }
            return QuotaPool(id: key, name: entry["limitName"].string ?? key, windows: windows,
                             reached: entry["rateLimitReachedType"].string, hasCredits: entry["credits"]["hasCredits"].bool,
                             unlimited: entry["credits"]["unlimited"].bool, creditBalance: entry["credits"]["balance"].string,
                             spendControlReached: entry["spendControlReached"].bool, modelSlug: entry["normalModelSlug"].string)
        }
        let accountID = result["accountId"].string
        let confirmed = source == .read && profile.authorization == .connected &&
            accountID != nil && accountID == profile.identity?.accountID
        let issue: Issue? = if pools.isEmpty { .empty }
        else if pools.contains(where: \.unknownReason) { .unknownSignal }
        else if pools.allSatisfy({ $0.windows.isEmpty }) { .missingWindow }
        else if !confirmed { .unverified }
        else { nil }
        return Self(profileID: profile.id, scope: profile.scope ?? "unverified", capturedAt: date,
                    source: source, pools: pools, confirmed: confirmed,
                    ordinaryUsageAllowed: confirmed ? result["ordinaryUsageAllowed"].bool : nil,
                    resetCredits: confirmed ? result["rateLimitResetCredits"]["availableCount"].int : nil, issue: issue)
    }
}
