import Foundation

package enum ProfileKind: String, Codable, CaseIterable, Sendable {
    case chatGPT, openAI, organization
}

package enum Authorization: String, Codable, Sendable {
    case needsLogin, verificationRequired, connected
}

package enum Availability: String, Codable, Sendable {
    case unknown, ready, denied, offline
}

package enum Target: String, Codable, CaseIterable, Sendable, Identifiable {
    case embedded, cli, ide, desktop, api
    package var id: String { rawValue }
}

package struct Identity: Codable, Equatable, Sendable {
    package var email: String?
    package var userID: String?
    package var accountID: String?
    package var workspace: String?
    package var plan: String?

    package init(email: String? = nil, userID: String? = nil, accountID: String? = nil,
                 workspace: String? = nil, plan: String? = nil) {
        self.email = email
        self.userID = userID
        self.accountID = accountID
        self.workspace = workspace
        self.plan = plan
    }

    package var scope: String {
        if let accountID { return "account:" + accountID }
        return "observed:" + [userID ?? email?.lowercased() ?? "", workspace ?? ""].joined(separator: "|")
    }

    package func matches(_ current: Self) -> Bool {
        if let userID, let other = current.userID {
            guard userID == other else { return false }
        } else {
            guard let email, email.caseInsensitiveCompare(current.email ?? "") == .orderedSame else { return false }
        }
        if let accountID { return accountID == current.accountID }
        return workspace == current.workspace
    }
}

package struct Profile: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package var name: String
    package let kind: ProfileKind
    package var color: String = "indigo"
    package var tags: [String] = []
    package var group: String = ""
    package var pinned = false
    package var monitoring = true
    package var archived = false
    package var expectedEmail: String? = nil
    package var identity: Identity? = nil
    package var authorization: Authorization = .needsLogin
    package var availability: Availability = .unknown
    package var problem: Failure? = nil
    package var api: APIProfile? = nil
    package var multiWorkspaceHome: Bool? = nil
    package var codexAPIKeyPresent: Bool? = nil
    package let createdAt: Date

    package init(id: UUID = UUID(), name: String, kind: ProfileKind, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.kind = kind
        self.createdAt = createdAt
    }

    package var workspace: String? { identity?.workspace ?? api?.project }
    package var scope: String? { identity?.scope ?? api.map { "api:" + ($0.project ?? id.uuidString) } }
    package var eligibleForWork: Bool {
        authorization == .connected && availability != .denied && !archived
    }

    package func portable() -> Profile {
        var copy = self
        copy.identity = nil
        copy.authorization = .needsLogin
        copy.availability = .unknown
        copy.problem = nil
        copy.multiWorkspaceHome = nil
        copy.codexAPIKeyPresent = nil
        return copy
    }
}

package enum Adapter: String, Codable, CaseIterable, Sendable {
    case openAI, anthropic, gemini
}

package struct APIProfile: Codable, Equatable, Sendable {
    package var endpoint: URL
    package var project: String?
    package var adapter: Adapter
    package var models: [String]
    package var aliases: [String: String]
    package var routing: ModelRouting?

    package init(endpoint: URL, project: String? = nil, adapter: Adapter = .openAI,
                 models: [String] = [], aliases: [String: String] = [:], routing: ModelRouting? = nil) {
        self.endpoint = endpoint
        self.project = project
        self.adapter = adapter
        self.models = models
        self.aliases = aliases
        self.routing = routing
    }
}

package struct Project: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package var name: String
    package var path: String
    package var profileID: UUID?
    package var backupProfileID: UUID? = nil
    package var pinned = false
    package var sharedAccess = false
    package var lastOpened: Date? = nil

    package init(id: UUID = UUID(), name: String, path: String, profileID: UUID? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.profileID = profileID
    }
}

package enum JobPhase: String, Codable, Sendable {
    case queued, starting, running, blockedByQuota, interrupted, needsReview, completed, failed, cancelled

    package var holdsProject: Bool { [.queued, .starting, .running].contains(self) }
    package var mayHaveEffects: Bool { [.starting, .running, .needsReview].contains(self) }
}

package struct AutomaticContinuation: Codable, Equatable, Sendable {
    package let profileID: UUID
    package var failure: Failure? = nil

    package init(profileID: UUID) { self.profileID = profileID }
}

package struct Job: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let profileID: UUID
    package let workspace: String
    package let projectID: UUID
    package var threadID: String? = nil
    package var turnID: String? = nil
    package var phase: JobPhase = .queued
    package var blockedPool: String? = nil
    package var model: String? = nil
    package var quotaSignal: Bool? = nil
    package var automaticContinuation: AutomaticContinuation? = nil
    package var updatedAt: Date
    package var reconciledAt: Date? = nil

    package init(id: UUID = UUID(), profileID: UUID, workspace: String, projectID: UUID, now: Date = .now) {
        self.id = id
        self.profileID = profileID
        self.workspace = workspace
        self.projectID = projectID
        self.updatedAt = now
    }

    package var canContinueOnAnotherProfile: Bool {
        phase == .blockedByQuota || phase == .interrupted || (phase == .needsReview && quotaSignal == true)
    }

    package func transitioning(to newPhase: JobPhase, now: Date = .now) throws -> Job {
        if phase == newPhase { return self }
        let allowed: Set<JobPhase> = switch phase {
        case .queued: [.starting, .cancelled, .blockedByQuota, .interrupted]
        case .starting: [.running, .failed, .needsReview, .blockedByQuota, .interrupted, .completed, .cancelled]
        case .running: [.completed, .failed, .interrupted, .needsReview, .blockedByQuota, .cancelled]
        case .blockedByQuota: [.needsReview, .interrupted, .cancelled]
        case .needsReview: [.completed, .interrupted, .failed, .cancelled, .blockedByQuota]
        case .interrupted, .completed, .failed, .cancelled: []
        }
        guard allowed.contains(newPhase) else { throw Failure.conflict }
        var copy = self
        copy.phase = newPhase
        copy.updatedAt = now
        return copy
    }
}

package struct Selection: Codable, Equatable, Sendable {
    package var profileID: UUID?
    package var previousID: UUID?
    package var generation: Int
    package var changedAt: Date?
    package var automated: Bool

    package init(profileID: UUID? = nil, previousID: UUID? = nil, generation: Int = 0,
                 changedAt: Date? = nil, automated: Bool = false) {
        self.profileID = profileID
        self.previousID = previousID
        self.generation = generation
        self.changedAt = changedAt
        self.automated = automated
    }
}

package struct SwitchEvent: Codable, Equatable, Identifiable, Sendable {
    package enum Reason: String, Codable, Sendable { case manual, suggested, quota, noCandidate, failed, restored, archived }
    package let id: UUID
    package let date: Date
    package let target: Target
    package let projectID: UUID?
    package let previousID: UUID?
    package let profileID: UUID?
    package let reason: Reason

    package init(date: Date = .now, target: Target, projectID: UUID? = nil, previousID: UUID?,
                 profileID: UUID?, reason: Reason) {
        id = UUID()
        self.date = date
        self.target = target
        self.projectID = projectID
        self.previousID = previousID
        self.profileID = profileID
        self.reason = reason
    }
}

package struct GatewayClient: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package var label: String
    package var profileID: UUID
    package var models: [String]
    package var rpm: Int
    package var expiresAt: Date?
    package var enabled = true
    package var activeHours: [Int]? = nil
    package var dailyTokenBudget: Int? = nil
    package var allowedIPs: [String]? = nil
    package var revoked: Bool? = nil

    package init(id: UUID = UUID(), label: String, profileID: UUID, models: [String],
                 rpm: Int = 30, expiresAt: Date? = nil) {
        self.id = id
        self.label = label
        self.profileID = profileID
        self.models = models
        self.rpm = rpm
        self.expiresAt = expiresAt
    }
}

package struct UsageSample: Codable, Equatable, Identifiable, Sendable {
    package enum Source: String, Codable, Sendable { case gateway, appServer }
    package let id: UUID
    package let date: Date
    package let source: Source
    package let profileID: UUID
    package var clientID: UUID?
    package var model: String?
    package var input: Int?
    package var output: Int?
    package var latencyMs: Int?
    package var status: Int?
    package var estimatedCost: UsageEstimate? = nil
    package var firstOutputMs: Int? = nil
    package var transportOutcome: TransportOutcome? = nil

    package enum TransportOutcome: String, Codable, Sendable {
        case connectTimeout, firstContentTimeout, streamIdleTimeout, writeTimeout, requestDeadline, disconnected
    }

    package init(id: UUID = UUID(), date: Date = .now, source: Source, profileID: UUID, clientID: UUID? = nil,
                 model: String? = nil, input: Int? = nil, output: Int? = nil, latencyMs: Int? = nil, status: Int? = nil) {
        self.id = id
        self.date = date
        self.source = source
        self.profileID = profileID
        self.clientID = clientID
        self.model = model
        self.input = input
        self.output = output
        self.latencyMs = latencyMs
        self.status = status
    }
}

package struct Settings: Codable, Equatable, Sendable {
    package var executable: String? = nil
    package var monitor = true
    package var notifications = false
    package var quietHours: [Int] = []
    package var warningPercent = 80
    package var swipeSelect = false
    package var experimentalWorkspaces = false
    package var retentionDays = 30
    package var proxyHost: String? = nil
    package var proxyPort: Int? = nil
    package var proxyCA: String? = nil
    package var port = 8427
    package var rules: [Rule] = []

    package init() {}
}
