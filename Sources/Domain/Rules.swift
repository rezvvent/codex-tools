import Foundation

package struct Rule: Codable, Equatable, Identifiable, Sendable {
    package enum Mode: String, Codable, CaseIterable, Sendable { case off, suggest, separateWork }
    package let id: UUID
    package var mode: Mode
    package var target: Target
    package var projectID: UUID
    package var priority: [UUID]

    package init(id: UUID = UUID(), mode: Mode, target: Target, projectID: UUID, priority: [UUID]) {
        self.id = id
        self.mode = mode
        self.target = target
        self.projectID = projectID
        self.priority = priority
    }
}

package struct RuleDecision: Codable, Equatable, Sendable {
    package enum Exclusion: String, Codable, Sendable {
        case originalProfile, archived, access, unconfirmedScope, stale, quota, billing, unlisted, projectBinding, target
    }

    package var chosen: UUID?
    package var excluded: [UUID: Exclusion]
    package var mode: Rule.Mode

    package static func evaluate(_ rule: Rule, origin: Profile, project: Project, profiles: [Profile],
                                 snapshots: [UUID: QuotaSnapshot], now: Date = .now) -> Self {
        var excluded: [UUID: Exclusion] = [:]
        var eligible: [Profile] = []
        let positions = Dictionary(rule.priority.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        for profile in profiles {
            let snapshot = snapshots[profile.id]
            let reason: Exclusion? = if rule.mode == .off || (rule.target != .embedded && rule.target != .cli) { .target }
            else if project.id != rule.projectID || project.profileID != nil { .projectBinding }
            else if profile.id == origin.id { .originalProfile }
            else if positions[profile.id] == nil { .unlisted }
            else if profile.archived { .archived }
            else if !profile.eligibleForWork || profile.availability != .ready { .access }
            else if profile.kind != origin.kind || profile.kind != .chatGPT { .billing }
            else if profile.identity?.accountID == nil || snapshot?.confirmed != true || snapshot?.scope != profile.scope { .unconfirmedScope }
            else if snapshot?.isFresh(at: now) != true { .stale }
            else if snapshot?.ordinaryUsageAllowed == false || ![.available, .warning].contains(snapshot?.state(at: now)) { .quota }
            else { nil }
            if let reason { excluded[profile.id] = reason } else { eligible.append(profile) }
        }
        eligible.sort {
            let first = positions[$0.id] ?? Int.max
            let second = positions[$1.id] ?? Int.max
            if first != second { return first < second }
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.id.uuidString < $1.id.uuidString
        }
        return Self(chosen: eligible.first?.id, excluded: excluded, mode: rule.mode)
    }
}

package struct WorkspaceView: Codable, Sendable {
    package var profiles: [Profile]
    package var projects: [Project]
    package var snapshots: [UUID: QuotaSnapshot]
    package var targets: [String: Selection]
    package var jobs: [Job]
    package var events: [SwitchEvent]
    package var samples: [UsageSample]
    package var clients: [GatewayClient]
    package var settings: Settings

    package init(profiles: [Profile] = [], projects: [Project] = [], snapshots: [UUID: QuotaSnapshot] = [:],
                 targets: [String: Selection] = [:], jobs: [Job] = [], events: [SwitchEvent] = [],
                 samples: [UsageSample] = [], clients: [GatewayClient] = [], settings: Settings = Settings()) {
        self.profiles = profiles
        self.projects = projects
        self.snapshots = snapshots
        self.targets = targets
        self.jobs = jobs
        self.events = events
        self.samples = samples
        self.clients = clients
        self.settings = settings
    }
}

package enum BackupConflict: String, Codable, Sendable { case keep, replace, fail }

package struct Backup: Codable, Sendable {
    package let format: Int
    package var profiles: [Profile]
    package var projects: [Project]
    package var targets: [String: UUID]
    package var settings: Settings

    package init(profiles: [Profile], projects: [Project], targets: [String: UUID], settings: Settings) {
        self.format = 1
        self.profiles = profiles.map { $0.portable() }
        self.projects = projects
        self.targets = targets
        self.settings = settings
    }
}

package struct BackupReport: Codable, Sendable {
    package var profiles: Int
    package var projects: Int
    package var conflicts: [String]
    package var errors: [String]
    package var applied: Bool

    package init(profiles: Int, projects: Int, conflicts: [String], errors: [String], applied: Bool) {
        self.profiles = profiles
        self.projects = projects
        self.conflicts = conflicts
        self.errors = errors
        self.applied = applied
    }
}
