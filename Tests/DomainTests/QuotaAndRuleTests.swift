import Domain
import Foundation
import Testing

private func account(_ name: String) -> Profile {
    var profile = Profile(name: name, kind: .chatGPT)
    profile.identity = Identity(email: name + "@example.test", userID: "user-" + name, accountID: "ws-" + name)
    profile.authorization = .connected
    profile.availability = .ready
    return profile
}

private func snapshot(_ profile: Profile, at time: Date, used: Double = 25,
                      expires: Date? = nil, confirmed: Bool = true) throws -> QuotaSnapshot {
    QuotaSnapshot(profileID: profile.id, scope: try #require(profile.scope), capturedAt: time,
                  source: .read, pools: [QuotaPool(id: "codex", name: "Codex", windows: [
                    QuotaWindow(.primary, used: used, minutes: 90, resetsAt: expires)
                  ])], confirmed: confirmed, ordinaryUsageAllowed: true)
}

@Test func quotaDecodesProviderWindowsAndLegacyShape() throws {
    let profile = account("personal")
    let captured = Date(timeIntervalSince1970: 1_840_000_000)
    let expires = 1_840_000_600
    let data: JSON = .object([
        "accountId": .string("ws-personal"),
        "rateLimits": .object(["limitId": .string("codex"), "primary": .object(["usedPercent": .integer(2)])]),
        "rateLimitsByLimitId": .object([
            "codex": .object([
                "limitName": .string("Shared capacity"),
                "primary": .object(["usedPercent": .number(115.5), "windowDurationMins": .integer(37),
                                    "resetsAt": .integer(Int64(expires))]),
                "secondary": .object(["usedPercent": .integer(-4), "windowDurationMins": .integer(0)])
            ]),
            "review": .object(["limitName": .string("Review"), "secondary": .object(["usedPercent": .integer(44)])]),
            "unreported": .object([:])
        ]),
        "rateLimitResetCredits": .object(["availableCount": .integer(2)]),
        "unknownField": .array([])
    ])
    let observed = QuotaSnapshot.decode(from: data, profile: profile, source: .read, at: captured)
    #expect(observed.confirmed)
    #expect(observed.resetCredits == 2)
    #expect(observed.pools.map(\.id) == ["codex", "review"])
    #expect(observed.pools.first?.name == "Shared capacity")
    #expect(observed.windows.map(\.visibleUsed) == [100, 0, 44])
    #expect(observed.windows.first?.used == 115.5)
    #expect(observed.windows.first?.minutes == 37)
    #expect(observed.windows.first?.resetsAt == Date(timeIntervalSince1970: Double(expires)))
    #expect(observed.pools[0].windows[1].minutes == nil)
    #expect(observed.pools[1].windows.map(\.id) == [.secondary])
    #expect(observed.state(at: captured) == .exhausted)
    let main = try #require(observed.pools.first)
    #expect(!observed.verifiedBlock(in: main, at: captured))

    let legacy = QuotaSnapshot.decode(from: .object(["rateLimits": data["rateLimits"]]), profile: profile,
                                     source: .notification, at: captured)
    #expect(legacy.pools.map(\.id) == ["codex"])
    #expect(legacy.windows.map(\.visibleUsed) == [2])
    #expect(!legacy.confirmed)
    #expect(legacy.issue == .unverified)
}

@Test func quotaRequiresProviderConfirmationAndHonorsCredits() throws {
    let profile = account("work")
    let now = Date(timeIntervalSince1970: 1_840_000_000)
    let window: JSON = .object(["usedPercent": .integer(100), "resetsAt": .integer(1_840_000_900)])
    func observed(_ scope: String, _ reason: String, credits: Bool, source: QuotaSnapshot.Source = .read) -> QuotaSnapshot {
        QuotaSnapshot.decode(from: .object([
            "accountId": .string(scope),
            "rateLimits": .object(["primary": window, "rateLimitReachedType": .string(reason),
                                   "credits": .object(["hasCredits": .bool(credits)])])
        ]), profile: profile, source: source, at: now)
    }

    let confirmed = observed("ws-work", "workspace_member_usage_limit_reached", credits: false)
    #expect(confirmed.verifiedBlock(in: try #require(confirmed.pools.first), at: now))
    let blockedByCreditPolicy = observed("ws-work", "workspace_member_usage_limit_reached", credits: true)
    #expect(!blockedByCreditPolicy.verifiedBlock(in: try #require(blockedByCreditPolicy.pools.first), at: now))
    let staleNotification = observed("ws-work", "rate_limit_reached", credits: false, source: .notification)
    #expect(!staleNotification.verifiedBlock(in: try #require(staleNotification.pools.first), at: now))
    let differentAccount = observed("ws-different", "rate_limit_reached", credits: false)
    #expect(!differentAccount.confirmed)
    #expect(!differentAccount.verifiedBlock(in: try #require(differentAccount.pools.first), at: now))
    let unknown = observed("ws-work", "new_provider_reason", credits: false)
    #expect(unknown.issue == .unknownSignal)
    #expect(!unknown.verifiedBlock(in: try #require(unknown.pools.first), at: now))
    #expect(QuotaSnapshot.decode(from: .object([:]), profile: profile, source: .read, at: now).issue == .empty)
}

@Test func resetRemainsUnconfirmedAcrossDaylightSavingTransition() throws {
    let profile = account("work")
    let parser = ISO8601DateFormatter()
    let before = try #require(parser.date(from: "2025-03-09T09:59:30Z"))
    let reset = try #require(parser.date(from: "2025-03-09T10:00:30Z"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    #expect(calendar.component(.hour, from: before) == 1)
    #expect(calendar.component(.hour, from: reset) == 3)
    #expect(reset.timeIntervalSince(before) == 60)
    let cached = try snapshot(profile, at: before, used: 87, expires: reset)
    #expect(cached.state(at: before, threshold: 85) == .warning)
    #expect(cached.state(at: reset) == .awaiting)
    #expect(!cached.recovered(at: reset))
    let stale = try snapshot(profile, at: before, expires: reset.addingTimeInterval(3600))
    #expect(stale.state(at: before.addingTimeInterval(1201)) == .stale)
    #expect(!stale.isFresh(at: before.addingTimeInterval(-1)))
}

@Test func selectionIsProjectBoundAndUsesOnlyFreshConfirmedWorkspaceSnapshots() throws {
    let now = Date(timeIntervalSince1970: 1_840_000_000)
    let origin = account("A")
    let fresh = account("B")
    let stale = account("C")
    var denied = account("D")
    denied.availability = .denied
    let unconfirmed = account("E")
    let unlisted = account("F")
    var project = Project(name: "Separate task", path: "/tmp/Separate task")
    let rule = Rule(mode: .separateWork, target: .embedded, projectID: project.id, priority: [denied.id, stale.id, unconfirmed.id, fresh.id])
    let data = try [
        fresh.id: snapshot(fresh, at: now),
        stale.id: snapshot(stale, at: now.addingTimeInterval(-1201)),
        denied.id: snapshot(denied, at: now),
        unconfirmed.id: snapshot(unconfirmed, at: now, confirmed: false),
        unlisted.id: snapshot(unlisted, at: now)
    ]
    let profiles = [origin, fresh, stale, denied, unconfirmed, unlisted]
    let decision = RuleDecision.evaluate(rule, origin: origin, project: project, profiles: profiles, snapshots: data, now: now)
    #expect(decision.chosen == fresh.id)
    #expect(decision.excluded == [origin.id: .originalProfile, stale.id: .stale, denied.id: .access,
                                  unconfirmed.id: .unconfirmedScope, unlisted.id: .unlisted])
    project.profileID = origin.id
    let bound = RuleDecision.evaluate(rule, origin: origin, project: project, profiles: profiles, snapshots: data, now: now)
    #expect(bound.chosen == nil)
    #expect(bound.excluded[fresh.id] == .projectBinding)
    let solo = RuleDecision.evaluate(rule, origin: origin, project: Project(id: project.id, name: "Different", path: "/tmp/Different"),
                                     profiles: [origin], snapshots: [:], now: now)
    #expect(solo.chosen == nil)
}

@Test func modelRoutesUseExplicitCompatibleCandidatesAndPrices() throws {
    let prices = [
        "large": ModelPrice(inputUSDPerMillion: 5, outputUSDPerMillion: 10, source: "Fixture", date: "2026-12-06"),
        "small": ModelPrice(inputUSDPerMillion: 1, outputUSDPerMillion: 2, source: "Fixture", date: "2026-12-06")
    ]
    let policy = ModelRouting(rules: [
        ModelRouteRule(pattern: "review", candidates: ["large", "small"], mode: .lowerPrice),
        ModelRouteRule(pattern: "group-*", candidates: ["large", "small"])
    ], capabilities: ["large": [.streaming, .tools], "small": [.streaming]], prices: prices)
    try policy.validate(models: ["large", "small"])
    let model = APIProfile(endpoint: try #require(URL(string: "https://api.openai.com/v1")), models: ["large", "small"], routing: policy)
    #expect(try ModelRoute.resolve("review", profile: model, clientModels: model.models, requirements: [.streaming]).model == "small")
    #expect(try ModelRoute.resolve("review", profile: model, clientModels: model.models, requirements: [.tools]).model == "large")
    #expect(try ModelRoute.resolve("group-x", profile: model, clientModels: model.models).model == "large")
    #expect(throws: Failure.unsupported) { _ = try ModelRoute.resolve("review", profile: model, clientModels: ["small"], requirements: [.tools]) }
    #expect(throws: Failure.forbidden) { _ = try ModelRoute.resolve("unmapped", profile: model, clientModels: model.models) }
    #expect(prices["small"]?.estimate(input: 1_000_000, output: 1_000_000)?.usd == 3)
}
