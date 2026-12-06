import CodexRuntime
import Domain
import Foundation
import Storage

package struct ProfileEdit: Codable, Sendable {
    package var name: String?
    package var color: String?
    package var group: String?
    package var tags: [String]?
    package var pinned: Bool?
    package var monitoring: Bool?
    package var archived: Bool?

    package init(name: String? = nil, color: String? = nil, group: String? = nil, tags: [String]? = nil,
                 pinned: Bool? = nil, monitoring: Bool? = nil, archived: Bool? = nil) {
        self.name = name
        self.color = color
        self.group = group
        self.tags = tags
        self.pinned = pinned
        self.monitoring = monitoring
        self.archived = archived
    }
}

package struct LoginState: Codable, Sendable {
    package enum Phase: String, Codable, Sendable { case awaitingBrowser, confirmIdentity, mismatch, failed }
    package let profileID: UUID
    package var phase: Phase
    package var url: URL?
    package var code: String?
    package var identity: Identity?
    package var problem: Failure?
}

package struct WorkspaceOption: Codable, Identifiable, Sendable {
    package var id: String { accountID }
    package let accountID: String
    package let name: String
    package let current: Bool
}

package actor Profiles {
    private struct Attempt {
        let localID: UUID
        let profileID: UUID
        let generation: UUID
        let lease: FileLease
        let workspace: String?
        var serverID: String?
        var state: LoginState
        let started: Date
    }

    private struct Verified {
        let runtime: UUID
        let identity: Identity
        let date: Date
    }

    private let store: Store
    private let paths: WorkspacePaths
    private let runtimes: RuntimePool
    private let secrets: Secrets
    private var attempt: Attempt?
    private var entering: UUID?
    private var editing: Set<UUID> = []
    private var earlyCompletion: RuntimeEvent?
    private var verified: [UUID: Verified] = [:]
    private var apiGeneration: [UUID: UUID] = [:]
    private var apiPreparing: Set<UUID> = []
    private var failures: [UUID: LoginState] = [:]

    package init(store: Store, paths: WorkspacePaths, runtimes: RuntimePool) {
        self.store = store
        self.paths = paths
        self.runtimes = runtimes
        secrets = Secrets(paths: paths)
    }

    package func add(name: String, kind: ProfileKind, expectedEmail: String? = nil, api: APIProfile? = nil) throws -> Profile {
        var profile = Profile(name: try Self.label(name, max: 100), kind: kind)
        if let expectedEmail, !expectedEmail.isEmpty { profile.expectedEmail = try Self.label(expectedEmail, max: 254) }
        profile.api = api
        _ = try paths.home(profile.id)
        try store.save(profile)
        return profile
    }

    package func edit(_ ids: [UUID], changes: ProfileEdit) throws {
        guard ids.count <= 1000 else { throw Failure.invalidInput }
        var updates: [Profile] = []
        for id in Set(ids) {
            guard !editing.contains(id), entering != id, attempt?.profileID != id else { throw Failure.busy }
            var value = try store.profile(id)
            if let name = changes.name { value.name = try Self.label(name, max: 100) }
            if let group = changes.group { value.group = group.isEmpty ? "" : try Self.label(group, max: 100) }
            if let color = changes.color {
                guard ["indigo", "teal", "amber", "rose", "slate"].contains(color) else { throw Failure.invalidInput }
                value.color = color
            }
            if let tags = changes.tags {
                value.tags = try Set(tags.map { try Self.label($0, max: 50) }).sorted()
            }
            if let pinned = changes.pinned { value.pinned = pinned }
            if let monitoring = changes.monitoring { value.monitoring = monitoring }
            if let archived = changes.archived { value.archived = archived }
            updates.append(value)
        }
        try store.saveProfiles(updates)
    }

    private static func label(_ value: String, max: Int) throws -> String {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty, result.count <= max, !result.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else { throw Failure.invalidInput }
        return result
    }

    package func loginState(_ id: UUID) -> LoginState? {
        attempt?.profileID == id ? attempt?.state : failures[id]
    }

    package func activeIDs() -> Set<UUID> {
        Set(editing).union([attempt?.profileID, entering].compactMap { $0 })
    }

    package func begin(_ id: UUID, device: Bool) async throws -> LoginState {
        guard attempt == nil, entering == nil, !editing.contains(id) else { throw Failure.busy }
        let profile = try store.profile(id)
        guard profile.kind == .chatGPT, !profile.archived else { throw Failure.unsupported }
        let lease = try changeLease(id)
        entering = id
        defer { entering = nil }
        verified[id] = nil
        failures[id] = nil
        let server = try await runtimes.server(for: id, settings: store.settings())
        if device && !server.contract.deviceCode { throw Failure.unsupported }
        let local = UUID()
        let previous = try store.profile(id)
        var marked = previous
        marked.authorization = .verificationRequired
        marked.problem = nil
        try store.save(marked)
        let state = LoginState(profileID: id, phase: .awaitingBrowser)
        attempt = Attempt(localID: local, profileID: id, generation: server.generation, lease: lease, workspace: nil,
                          serverID: nil, state: state, started: .now)
        do {
            let response = try await server.request("account/login/start", ["type": .string(device ? "chatgptDeviceCode" : "chatgpt")])
            guard var live = attempt, live.localID == local,
                  let loginID = response["loginId"].string,
                  let url = Self.authURL(response[device ? "verificationUrl" : "authUrl"].string) else { throw Failure.incompatible }
            live.serverID = loginID
            live.state.url = url
            live.state.code = response["userCode"].string
            attempt = live
            if let early = earlyCompletion {
                earlyCompletion = nil
                await handle(id, event: early)
            }
            return loginState(id) ?? live.state
        } catch {
            if attempt?.localID == local {
                attempt = nil
                earlyCompletion = nil
                try? store.save(previous)
                await runtimes.discard(id)
            }
            throw error
        }
    }

    private static func authURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.scheme == "https",
              url.user == nil, url.password == nil, let host = url.host?.lowercased(),
              host == "openai.com" || host.hasSuffix(".openai.com") ||
              host == "chatgpt.com" || host.hasSuffix(".chatgpt.com") else { return nil }
        return url
    }

    private func changeLease(_ id: UUID) throws -> FileLease {
        guard !editing.contains(id), !(try store.jobs(profileID: id)).contains(where: { $0.phase.holdsProject }) else {
            throw Failure.busy
        }
        return try FileLease(paths.activityLock(id))
    }

    package func handle(_ id: UUID, event: RuntimeEvent) async {
        if event.method == "account/updated" {
            verified[id] = nil
            return
        }
        guard event.method == "account/login/completed", let live = attempt,
              live.profileID == id, live.generation == event.generation,
              live.state.phase == .awaitingBrowser else { return }
        guard let serverID = live.serverID else {
            earlyCompletion = event
            return
        }
        guard event.params["loginId"].string == serverID else { return }
        guard event.params["success"].bool == true else {
            fail(live, .authentication)
            return
        }
        do {
            guard let server = await runtimes.current(id, generation: live.generation) else { throw Failure.transport }
            let identity = try await observe(server, expectedScope: live.workspace)
            guard var current = attempt, current.localID == live.localID else { return }
            let profile = try store.profile(id)
            current.state.identity = identity
            current.state.code = nil
            current.state.url = nil
            if let workspace = live.workspace {
                guard identity.accountID == workspace,
                      profile.identity?.userID == nil || profile.identity?.userID == identity.userID else { throw Failure.forbidden }
                try attach(profile, identity: identity, generation: live.generation)
                attempt = nil
                return
            }
            let mismatched = profile.expectedEmail.map { expected in
                expected.caseInsensitiveCompare(identity.email ?? "") != .orderedSame
            } ?? false
            let changed = profile.identity.map { !$0.matches(identity) } ?? false
            current.state.phase = mismatched || changed ? .mismatch : .confirmIdentity
            attempt = current
        } catch {
            if attempt?.localID == live.localID { fail(live, error as? Failure ?? .unavailable) }
        }
    }

    private func fail(_ live: Attempt, _ cause: Failure) {
        var state = live.state
        state.phase = .failed
        state.url = nil
        state.code = nil
        state.problem = cause
        failures[live.profileID] = state
        attempt = nil
        if var profile = try? store.profile(live.profileID) {
            profile.problem = cause
            profile.authorization = .needsLogin
            try? store.save(profile)
        }
    }

    package func confirm(_ id: UUID) async throws -> Profile {
        guard let live = attempt, live.profileID == id, live.state.phase == .confirmIdentity,
              let expected = live.state.identity, let server = await runtimes.current(id, generation: live.generation)
        else { throw Failure.conflict }
        let observed = try await observe(server)
        guard attempt?.localID == live.localID, expected.matches(observed) else { throw Failure.conflict }
        let profile = try store.profile(id)
        try attach(profile, identity: observed, generation: live.generation)
        attempt = nil
        failures[id] = nil
        return try store.profile(id)
    }

    private func attach(_ original: Profile, identity: Identity, generation: UUID) throws {
        var profile = original
        profile.identity = identity
        profile.authorization = .connected
        profile.availability = .ready
        profile.problem = nil
        try store.save(profile)
        verified[profile.id] = Verified(runtime: generation, identity: identity, date: .now)
    }

    package func cancel(_ id: UUID) async throws {
        guard let live = attempt, live.profileID == id else { throw Failure.notFound }
        guard !editing.contains(id) else { throw Failure.busy }
        editing.insert(id)
        defer { editing.remove(id) }
        attempt = nil
        earlyCompletion = nil
        failures[id] = nil
        defer { withExtendedLifetime(live.lease) {} }
        if let server = await runtimes.current(id, generation: live.generation) {
            if live.state.phase == .awaitingBrowser, let serverID = live.serverID {
                _ = try? await server.request("account/login/cancel", ["loginId": .string(serverID)])
            }
            // Stopping the isolated process prevents an in-flight browser callback from being attached later.
            await runtimes.discard(id)
        }
        var profile = try store.profile(id)
        profile.authorization = .needsLogin
        profile.availability = .unknown
        profile.problem = .authentication
        verified[id] = nil
        try store.save(profile)
    }

    package func expire() async {
        if let live = attempt, Date.now.timeIntervalSince(live.started) >= 600 {
            try? await cancel(live.profileID)
        }
    }

    package func disconnected(_ id: UUID, generation: UUID) {
        if verified[id]?.runtime == generation { verified[id] = nil }
        if apiGeneration[id] == generation { apiGeneration[id] = nil }
        if let live = attempt, live.generation == generation { fail(live, .transport) }
    }

    package func logout(_ id: UUID) async throws {
        guard attempt?.profileID != id, entering != id else { throw Failure.busy }
        let lease = try changeLease(id)
        editing.insert(id)
        defer { editing.remove(id); withExtendedLifetime(lease) {} }
        var profile = try store.profile(id)
        do {
            let legacyAPIKey = profile.kind == .openAI && profile.codexAPIKeyPresent == nil && profile.authorization == .connected
            if profile.kind == .chatGPT || profile.codexAPIKeyPresent == true || legacyAPIKey {
                let server = try await runtimes.server(for: id, settings: store.settings())
                _ = try await server.request("account/logout")
                await runtimes.discard(id)
            }
            if profile.kind != .chatGPT { try secrets.delete("api:" + id.uuidString) }
            profile.codexAPIKeyPresent = nil
            apiGeneration[id] = nil
            profile.authorization = .needsLogin
            profile.availability = .unknown
            profile.problem = nil
            verified[id] = nil
            try store.save(profile)
        } catch {
            profile.problem = error as? Failure ?? .unavailable
            try? store.save(profile)
            throw error
        }
    }

    package func remove(_ id: UUID, logout clear: Bool) async throws {
        guard !(try store.jobs(profileID: id)).contains(where: { $0.phase.holdsProject || $0.phase == .needsReview }),
              attempt?.profileID != id, entering != id, !editing.contains(id) else { throw Failure.busy }
        if clear { try await logout(id) }
        let lease = try changeLease(id)
        editing.insert(id)
        defer { editing.remove(id); withExtendedLifetime(lease) {} }
        try store.deleteProfile(id)
        await runtimes.discard(id)
    }

    package func connectAPI(_ id: UUID, key: String) throws -> Profile {
        let lease = try changeLease(id)
        defer { withExtendedLifetime(lease) {} }
        var profile = try store.profile(id)
        guard profile.kind != .chatGPT, profile.api != nil, !profile.archived else { throw Failure.unsupported }
        try secrets.set(key, for: "api:" + id.uuidString)
        apiGeneration[id] = nil
        if profile.authorization != .connected && profile.codexAPIKeyPresent == nil { profile.codexAPIKeyPresent = false }
        profile.authorization = .connected
        profile.availability = .ready
        profile.problem = nil
        try store.save(profile)
        return profile
    }

    private func prepareAPI(_ profile: Profile, server: AppServer) async throws {
        if apiGeneration[profile.id] == server.generation {
            let response = try await server.request("account/read", ["refreshToken": .bool(false)])
            if response["account"]["type"].string == "apiKey" { return }
        }
        let id = profile.id
        guard apiPreparing.insert(id).inserted else { throw Failure.busy }
        defer { apiPreparing.remove(id) }
        let key = try apiKey(id)
        var current = try store.profile(id)
        guard current.eligibleForWork, current.scope == profile.scope,
              current.api?.endpoint.absoluteString == "https://api.openai.com/v1" else { throw Failure.conflict }
        // Persist cleanup intent before sending the credential to the isolated runtime.
        current.codexAPIKeyPresent = true
        try store.save(current)
        _ = try await server.request("account/login/start", ["type": .string("apiKey"), "apiKey": .string(key)])
        let response = try await server.request("account/read", ["refreshToken": .bool(false)])
        guard response["account"]["type"].string == "apiKey" else { throw Failure.authentication }
        apiGeneration[id] = server.generation
    }

    package func workProfile(_ id: UUID) throws -> Profile {
        guard !editing.contains(id), attempt?.profileID != id, entering != id else { throw Failure.busy }
        let profile = try store.profile(id)
        guard profile.kind != .organization else { throw Failure.unsupported }
        guard profile.eligibleForWork else { throw profile.availability == .denied ? Failure.forbidden : Failure.authentication }
        return profile
    }

    package func ready(_ id: UUID, fresh: Bool = false) async throws -> (Profile, AppServer) {
        let profile = try workProfile(id)
        let server = try await runtimes.server(for: id, settings: store.settings())
        guard !editing.contains(id), attempt?.profileID != id, entering != id,
              let current = try? store.profile(id), current.eligibleForWork,
              current.scope == profile.scope else { throw Failure.conflict }
        if profile.kind == .openAI {
            try await prepareAPI(profile, server: server)
        } else {
            guard let identity = profile.identity else { throw Failure.authentication }
            if !fresh, let latest = verified[id], latest.runtime == server.generation, latest.identity == identity,
               Date.now.timeIntervalSince(latest.date) < 120 { return (current, server) }
            let observed = try await observe(server, onlyAccount: identity.accountID == nil)
            guard identity.matches(observed) else {
                if var changed = try? store.profile(id), !editing.contains(id), attempt?.profileID != id,
                   changed.identity == identity {
                    changed.authorization = .verificationRequired
                    changed.problem = .authentication
                    try? store.save(changed)
                }
                throw Failure.authentication
            }
            guard !editing.contains(id), attempt?.profileID != id,
                  try store.profile(id).identity == identity else { throw Failure.conflict }
            verified[id] = Verified(runtime: server.generation, identity: identity, date: .now)
        }
        return (try store.profile(id), server)
    }

    package func account(_ server: AppServer, refresh: Bool = false) async throws -> Identity {
        let value = try await server.request("account/read", ["refreshToken": .bool(refresh)])
        let account = value["account"]
        guard account["type"].string == "chatgpt" else { throw Failure.authentication }
        let identity = Identity(email: account["email"].string, userID: value["userId"].string,
                                workspace: account["workspaceName"].string, plan: account["planType"].string)
        guard identity.email != nil || identity.userID != nil else { throw Failure.authentication }
        return identity
    }

    private func observe(_ server: AppServer, onlyAccount: Bool = false, expectedScope: String? = nil) async throws -> Identity {
        var identity = try await account(server)
        if !onlyAccount {
            if let rate = try? await server.request("account/rateLimits/read") {
                identity.accountID = rate["accountId"].string
            }
            if identity.accountID == nil, server.contract.experimental, server.contract.supports("accountSession/list"),
               let sessions = try? await server.request("accountSession/list", ["refreshWorkspaceMetadata": .bool(false)]) {
                let active = sessions["sessions"].array?.first { $0["isActive"].bool == true && $0["sessionId"] == sessions["activeSessionId"] }
                if let active, active["userId"].string == identity.userID || active["email"].string == identity.email {
                    identity.accountID = active["selectedWorkspaceAccountId"].string
                }
            }
        }
        if let expectedScope, expectedScope != identity.accountID { throw Failure.authentication }
        return identity
    }

    package func workspaces(_ id: UUID) async throws -> [WorkspaceOption] {
        let (profile, server) = try await ready(id)
        guard profile.kind == .chatGPT, server.contract.experimental, server.contract.supports("accountSession/list"),
              server.contract.supports("accountSession/switch") else { throw Failure.unsupported }
        let result = try await server.request("accountSession/list", ["refreshWorkspaceMetadata": .bool(true)])
        guard let active = result["sessions"].array?.first(where: {
            $0["isActive"].bool == true && $0["sessionId"] == result["activeSessionId"]
        }) else { throw Failure.authentication }
        return (active["workspaces"].array ?? []).compactMap { workspace in
            guard let accountID = workspace["accountId"].string else { return nil }
            return WorkspaceOption(accountID: accountID, name: workspace["name"].string ?? accountID,
                                   current: accountID == active["selectedWorkspaceAccountId"].string)
        }
    }

    package func switchWorkspace(_ id: UUID, accountID: String, allowBrowser: Bool) async throws -> LoginState? {
        guard attempt == nil, entering == nil else { throw Failure.busy }
        let (profile, server) = try await ready(id, fresh: true)
        guard profile.kind == .chatGPT, server.contract.experimental, server.contract.supports("accountSession/switch"),
              attempt == nil, entering == nil else { throw Failure.unsupported }
        let lease = try changeLease(id)
        entering = id
        editing.insert(id)
        defer { editing.remove(id); entering = nil; withExtendedLifetime(lease) {} }
        let list = try await server.request("accountSession/list", ["refreshWorkspaceMetadata": .bool(true)])
        guard let session = list["sessions"].array?.first(where: { $0["isActive"].bool == true && $0["sessionId"] == list["activeSessionId"] }),
              let sessionID = session["sessionId"].string,
              session["workspaces"].array?.contains(where: { $0["accountId"].string == accountID }) == true,
              profile.identity?.userID == nil || profile.identity?.userID == session["userId"].string else { throw Failure.forbidden }
        var marked = profile
        marked.authorization = .verificationRequired
        marked.multiWorkspaceHome = true
        try store.save(marked)
        let local = UUID()
        attempt = Attempt(localID: local, profileID: id, generation: server.generation, lease: lease, workspace: accountID,
                          serverID: nil, state: LoginState(profileID: id, phase: .awaitingBrowser), started: .now)
        verified[id] = nil
        do {
            let result = try await server.request("accountSession/switch", [
                "sessionId": .string(sessionID), "accountId": .string(accountID), "allowBrowserLogin": .bool(allowBrowser)
            ])
            if let loginID = result["login_id"].string, let url = Self.authURL(result["auth_url"].string), var live = attempt {
                live.serverID = loginID
                live.state.url = url
                attempt = live
                if let event = earlyCompletion { earlyCompletion = nil; await handle(id, event: event) }
                return loginState(id)
            }
            let identity = try await observe(server, expectedScope: accountID)
            guard profile.identity?.userID == nil || identity.userID == profile.identity?.userID else { throw Failure.forbidden }
            try attach(try store.profile(id), identity: identity, generation: server.generation)
            attempt = nil
            return nil
        } catch {
            if attempt?.localID == local { attempt = nil; earlyCompletion = nil }
            throw error
        }
    }

    package func apiKey(_ id: UUID) throws -> String {
        guard let key = try secrets.read("api:" + id.uuidString) else { throw Failure.authentication }
        return key
    }

    package func checkKeychain() throws { try secrets.check() }

    package func stop() async {
        if let id = attempt?.profileID { try? await cancel(id) }
    }
}

extension Profiles {
    package func updateAPIConfiguration(_ id: UUID, api: APIProfile) throws -> Profile {
        var profile = try store.profile(id)
        guard !editing.contains(id), let current = profile.api else { throw Failure.unsupported }
        guard current.endpoint == api.endpoint, current.project == api.project, current.adapter == api.adapter else { throw Failure.conflict }
        profile.api = api
        try store.save(profile)
        return profile
    }
}
