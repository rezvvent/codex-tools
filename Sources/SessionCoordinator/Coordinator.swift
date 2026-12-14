import CodexRuntime
import Domain
import Foundation
import ProfileService
import Storage

package struct ChatSummary: Codable, Identifiable, Sendable {
    package let id: String
    package let title: String
    package let updatedAt: Date?
}

package struct Approval: Codable, Identifiable, Sendable {
    package let id: UUID
    package let jobID: UUID
    package let kind: String
    package let detail: String
}

package struct ChatState: Codable, Sendable {
    package var job: Job
    package var text: String
    package var cwd: String
    package var approvalPolicy: String?
    package var sandbox: String?
    package var approvals: [Approval]
    package var continuationID: UUID? = nil
}

package struct LaunchSpec: Codable, Sendable {
    package let runtime: RuntimeSpec
    package let profile: Profile
    package let project: Project?
    package var continuationThreadID: UUID? = nil
}

package actor Coordinator {
    private struct Live {
        var job: Job
        var progress: TaskProgress
        let server: AppServer
        let activity: FileLease
        let directory: FileLease
        let cwd: String
        var policy: String?
        var sandbox: String?
        var output = ""
    }

    private struct PendingApproval {
        let display: Approval
        let wireID: JSON
        let server: AppServer
        let method: String
    }

    private let store: Store
    private let paths: WorkspacePaths
    private let profiles: Profiles
    private let runtimes: RuntimePool
    private var running: [UUID: Live] = [:]
    private var output: [UUID: ChatState] = [:]
    private var approvals: [UUID: PendingApproval] = [:]
    private var automaticTasks: [UUID: Task<Void, Never>] = [:]
    private var manualGeneration: [String: Int] = [:]
    private var manualPending: Set<String> = []
    private var stopping = false
    private var changed: (@Sendable (Profile) async -> Void)?
    private var quotaNeeded: (@Sendable (UUID) async -> Void)?

    package init(store: Store, paths: WorkspacePaths, profiles: Profiles, runtimes: RuntimePool) {
        self.store = store
        self.paths = paths
        self.profiles = profiles
        self.runtimes = runtimes
    }

    package func connect(changed: @escaping @Sendable (Profile) async -> Void,
                         quotaNeeded: @escaping @Sendable (UUID) async -> Void) {
        self.changed = changed
        self.quotaNeeded = quotaNeeded
    }

    package func activeIDs() -> Set<UUID> { Set(running.values.map { $0.job.profileID }) }

    private func selectionKey(_ target: Target, project: UUID? = nil) -> String {
        target.rawValue + ":" + (project?.uuidString ?? "")
    }

    package func choose(_ id: UUID, target: Target, projectID: UUID? = nil, prepareDesktop: Bool = true) async throws -> Selection {
        guard !stopping, [.embedded, .cli, .desktop, .api].contains(target) else { throw Failure.unsupported }
        let key = selectionKey(target, project: projectID)
        let token = (manualGeneration[key] ?? 0) + 1
        manualGeneration[key] = token
        manualPending.insert(key)
        defer { if manualGeneration[key] == token { manualPending.remove(key) } }
        let before = try store.selection(target, projectID: projectID)
        let preparesDesktop = target == .desktop && prepareDesktop
        let lease: FileLease?
        do {
            lease = try FileLease(paths.activityLock(id), shared: true)
        } catch Failure.busy where target != .api && !preparesDesktop {
            // Older CLI sessions hold an exclusive lease. Verify the account on the next launch.
            lease = nil
        }
        defer { withExtendedLifetime(lease) {} }
        let profile: Profile
        if target == .api {
            profile = try store.profile(id)
            guard profile.kind != .chatGPT && profile.eligibleForWork && profile.api != nil else { throw Failure.authentication }
            _ = try await profiles.apiKey(id)
        } else {
            let server: AppServer?
            if lease != nil {
                (profile, server) = try await profiles.ready(id, fresh: target == .desktop)
            } else {
                profile = try await profiles.workProfile(id)
                guard profile.scope != nil else { throw Failure.authentication }
                server = nil
            }
            if target == .cli || target == .desktop {
                guard profile.multiWorkspaceHome != true else { throw Failure.unsupported }
            }
            if preparesDesktop, let server { try await server.prepareDesktopConfiguration() }
        }
        guard !stopping, manualGeneration[key] == token, profile.eligibleForWork else { throw Failure.conflict }
        if let projectID, let project = try store.projects().first(where: { $0.id == projectID }),
           let binding = project.profileID, binding != id { throw Failure.forbidden }
        return try store.switchSelection(target, projectID: projectID, to: id, expected: before.generation)
    }

    package func previous(target: Target, project: UUID?) async throws -> Selection {
        guard let id = try store.selection(target, projectID: project).previousID else { throw Failure.notFound }
        return try await choose(id, target: target, projectID: project, prepareDesktop: false)
    }

    package func project(_ id: UUID) throws -> Project {
        guard let project = try store.projects().first(where: { $0.id == id }) else { throw Failure.notFound }
        return project
    }

    package func putProject(_ value: Project) throws -> Project {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: value.path, isDirectory: &isDirectory),
              isDirectory.boolValue, value.path.hasPrefix("/") else { throw Failure.notFound }
        if let id = value.profileID {
            let profile = try store.profile(id)
            guard !profile.archived, profile.kind != .organization else { throw Failure.unsupported }
        }
        if let backup = value.backupProfileID {
            let profile = try store.profile(backup)
            guard !profile.archived, profile.kind != .organization else { throw Failure.unsupported }
        }
        try store.save(value)
        return value
    }

    package func worktree(_ id: UUID, destination: String) async throws -> Project {
        let original = try project(id)
        guard let canonical = SecureFiles.canonicalPath(destination, allowMissingLeaf: true),
              !FileManager.default.fileExists(atPath: canonical) else { throw Failure.conflict }
        let target = URL(fileURLWithPath: canonical, isDirectory: true)
        let lock = try FileLease(paths.projectLock(original.path))
        defer { withExtendedLifetime(lock) {} }
        let cwd = URL(fileURLWithPath: original.path)
        _ = try await Command.capture("/usr/bin/git", ["rev-parse", "--show-toplevel"], cwd: cwd)
        _ = try await Command.capture("/usr/bin/git", ["worktree", "add", "--detach", "--", target.path, "HEAD"], cwd: cwd, timeout: 60)
        return try putProject(Project(name: target.lastPathComponent, path: target.path, profileID: original.profileID))
    }

    private func resolve(target: Target, override: UUID?, in project: Project?) throws -> UUID {
        if let binding = project?.profileID {
            guard override == nil || override == binding else { throw Failure.forbidden }
            return binding
        }
        if let override { return override }
        let global = try store.selection(target)
        if let project {
            let selection = try store.selection(target, projectID: project.id)
            if let id = selection.profileID {
                if selection.automated,
                   let globalDate = global.changedAt, globalDate > (selection.changedAt ?? .distantPast) {
                    if let defaultID = global.profileID { return defaultID }
                }
                return id
            }
        }
        guard let id = global.profileID else { throw Failure.authentication }
        return id
    }

    package func prepareCLI(profile: UUID?, project: UUID?, cwd: String, preflight: Bool = false,
                            continuingFrom source: UUID? = nil, history: [JSON] = []) async throws -> LaunchSpec {
        guard !stopping else { throw Failure.cancelled }
        guard let canonical = SecureFiles.canonicalPath(cwd) else { throw Failure.notFound }
        let binding = if let project { try self.project(project) }
        else { try store.projects().filter { canonical == $0.path || canonical.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count } }
        let id: UUID
        let cwdPath: String
        if let source {
            guard !preflight, let binding, let project, binding.id == project, let profile, profile != source,
                  binding.backupProfileID == profile,
                  canonical == binding.path || canonical.hasPrefix(binding.path + "/") else { throw Failure.forbidden }
            id = profile
            cwdPath = canonical
        } else {
            id = try resolve(target: .cli, override: profile, in: binding)
            cwdPath = project == nil ? canonical : binding?.path ?? canonical
        }
        let lease = try FileLease(paths.activityLock(id), shared: true)
        let directory = preflight ? try paths.cliProjectLease(cwd: canonical, project: binding) : nil
        defer { withExtendedLifetime((lease, directory)) {} }
        let (ready, server) = try await profiles.ready(id, fresh: !preflight)
        guard ready.multiWorkspaceHome != true else { throw Failure.unsupported }
        try await server.checkConfiguration(cwd: cwdPath)
        let spec = try await runtimes.spec(for: id, settings: store.settings())
        var threadID: UUID?
        var current = try binding.map { try self.project($0.id) }
        if source != nil {
            guard current?.path == binding?.path, current?.backupProfileID == id else { throw Failure.conflict }
            if let snapshot = try store.confirmedSnapshot(for: ready),
               snapshot.pools.contains(where: { $0.id == "codex" && snapshot.verifiedBlock(in: $0, at: .now) }) {
                throw Failure.quotaBlocked
            }
            if !history.isEmpty, server.contract.supports("thread/inject_items") {
                threadID = try await seedCLIThread(spec, contract: server.contract, cwd: cwdPath, history: history)
                current = try binding.map { try self.project($0.id) }
                guard current?.path == binding?.path, current?.backupProfileID == id else { throw Failure.conflict }
            }
        }
        if !preflight, var updated = current {
            updated.lastOpened = .now
            try store.save(updated)
            current = updated
        }
        return LaunchSpec(runtime: spec, profile: ready, project: current, continuationThreadID: threadID)
    }

    private func seedCLIThread(_ spec: RuntimeSpec, contract: Contract, cwd: String, history: [JSON]) async throws -> UUID {
        guard history.count <= 40, history.allSatisfy({ item in
            let role = item["role"].string
            let fields = item["content"].array
            return item["type"].string == "message" && (role == "user" || role == "assistant") &&
                fields?.count == 1 && fields?.first?["type"].string == (role == "user" ? "input_text" : "output_text") &&
                (fields?.first?["text"].string?.utf8.count ?? Int.max) <= 12_000
        }), try Codec.encoder().encode(history).count <= 128 * 1024 else { throw Failure.invalidInput }
        // A loaded thread keeps a writer lease on its rollout. Use a short-lived
        // server so the interactive CLI can acquire that lease after seeding.
        let server = AppServer(spec: spec, contract: contract)
        do {
            try await server.start()
            let started = try await server.request("thread/start", ["cwd": .string(cwd), "ephemeral": .bool(false)])
            guard let id = started["thread"]["id"].string, let threadID = UUID(uuidString: id),
                  started["cwd"].string == cwd else { throw Failure.integrity }
            _ = try await server.request("thread/inject_items", ["threadId": .string(id), "items": .array(history)])
            await server.stop()
            return threadID
        } catch {
            await server.stop()
            throw error
        }
    }

    package func threads(project id: UUID, profile override: UUID? = nil) async throws -> [ChatSummary] {
        let project = try project(id)
        let profileID = try resolve(target: .embedded, override: override, in: project)
        let lease = try FileLease(paths.activityLock(profileID), shared: true)
        defer { withExtendedLifetime(lease) {} }
        let (profile, server) = try await profiles.ready(profileID)
        let ids = Set(try store.jobs(profileID: profileID).filter {
            $0.projectID == project.id && $0.workspace == profile.scope
        }.compactMap(\.threadID))
        guard !ids.isEmpty else { return [] }
        let response = try await server.request("thread/list", [
            "cwd": .string(project.path), "limit": .integer(100), "sourceKinds": .array([.string("appServer")])
        ])
        return (response["data"].array ?? []).compactMap { thread in
            guard let id = thread["id"].string, ids.contains(id) else { return nil }
            let title = thread["name"].string ?? thread["preview"].string ?? id
            return ChatSummary(id: id, title: String(title.prefix(150)),
                               updatedAt: thread["updatedAt"].double.map(Date.init(timeIntervalSince1970:)))
        }
    }

    package func models(_ id: UUID) async throws -> [String] {
        let lease = try FileLease(paths.activityLock(id), shared: true)
        defer { withExtendedLifetime(lease) {} }
        let (_, server) = try await profiles.ready(id)
        let result = try await server.request("model/list", ["limit": .integer(100)])
        return (result["data"].array ?? []).compactMap { $0["model"].string ?? $0["id"].string }
    }

    package func start(project projectID: UUID, profile override: UUID?, resume previous: UUID?, text: String,
                       model wanted: String? = nil) async throws -> ChatState {
        guard !stopping, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count < 250_000 else { throw Failure.invalidInput }
        let project = try project(projectID)
        let prior = try previous.map(store.job)
        if let prior {
            guard prior.projectID == project.id, override == nil || override == prior.profileID,
                  [.completed, .interrupted, .failed, .cancelled].contains(prior.phase), prior.threadID != nil else {
                throw prior.phase == .blockedByQuota ? Failure.quotaBlocked : Failure.unsafeResume
            }
        }
        let directory = try FileLease(paths.projectLock(project.path), shared: project.sharedAccess)
        return try await startTurn(in: project, profile: override, resume: prior, text: text, model: wanted, directory: directory)
    }

    package func continueTask(_ id: UUID, on destination: UUID, automatically: Bool = false) async throws -> ChatState {
        guard !stopping else { throw Failure.cancelled }
        let source = try store.job(id)
        guard source.profileID != destination else { throw Failure.invalidInput }
        if let continuation = try store.continuation(of: id) {
            guard continuation.profileID == destination else { throw Failure.conflict }
            return try chat(continuation.id)
        }
        guard source.canContinueOnAnotherProfile else { throw Failure.unsafeResume }
        let project = try project(source.projectID)
        _ = try resolveContinuation(destination, automatically: automatically, in: project)
        let directory = try FileLease(paths.projectLock(project.path))
        var progress: TaskProgress
        if let saved = try store.progress(for: id) {
            progress = saved
        } else {
            let turns = try await readHistory(for: source, cwd: project.path)
            guard !turns.contains(where: { $0["status"].string == "inProgress" }) else { throw Failure.unsafeResume }
            guard let restored = restoredProgress(turns, cwd: project.path) else { throw Failure.unsafeResume }
            progress = restored
        }
        guard progress.cwd == project.path, SecureFiles.canonicalPath(project.path) == project.path else { throw Failure.conflict }
        let gitStatus = try? await Command.capture("/usr/bin/git", ["--no-optional-locks", "-c", "core.fsmonitor=false",
                                                                   "status", "--short", "--branch", "--untracked-files=normal", "--", "."],
                                                    cwd: URL(fileURLWithPath: project.path), timeout: 5)
        progress.setGitStatus(gitStatus)
        try Task.checkCancellation()
        return try await startTurn(in: project, profile: destination, resume: nil, text: progress.continuationPrompt(),
                                   model: nil, directory: directory, handoff: (id, progress, automatically))
    }

    private func resolveContinuation(_ profileID: UUID, automatically: Bool, in project: Project) throws -> UUID {
        if project.backupProfileID == profileID { return profileID }
        guard !automatically else { throw Failure.cancelled }
        return try resolve(target: .embedded, override: profileID, in: project)
    }

    private func startTurn(in project: Project, profile override: UUID?, resume prior: Job?, text: String,
                           model wanted: String?, directory: FileLease,
                           handoff: (source: UUID, progress: TaskProgress, automatic: Bool)? = nil) async throws -> ChatState {
        guard !stopping else { throw Failure.cancelled }
        func selectedProfile(in project: Project) throws -> UUID {
            if let prior { return prior.profileID }
            if let handoff, let override {
                return try resolveContinuation(override, automatically: handoff.automatic, in: project)
            }
            return try resolve(target: .embedded, override: override, in: project)
        }
        let profileID = try selectedProfile(in: project)
        let activity = try FileLease(paths.activityLock(profileID), shared: true)
        let (profile, server) = try await profiles.ready(profileID)
        let currentProject = try self.project(project.id)
        guard !stopping, let scope = profile.scope, prior == nil || prior?.workspace == scope,
              currentProject.profileID == project.profileID, currentProject.path == project.path else { throw Failure.conflict }
        guard try selectedProfile(in: currentProject) == profileID else { throw Failure.conflict }
        var job = Job(profileID: profileID, workspace: scope, projectID: project.id)
        job.threadID = prior?.threadID
        job.model = wanted ?? prior?.model
        let blockedPool = try store.confirmedSnapshot(for: profile).flatMap { blockingPool(for: job, snapshot: $0) }
        if handoff != nil, blockedPool != nil { throw Failure.quotaBlocked }
        var progress = handoff?.progress ?? TaskProgress(cwd: project.path, objective: text)
        if let prior, let saved = try store.progress(for: prior.id), saved.cwd == project.path {
            progress = saved
            progress.addUserUpdate(text)
        }
        try store.admit(job, shared: handoff == nil && project.sharedAccess,
                        progress: progress, continuedFrom: handoff?.source)
        do {
            if let blockedPool {
                job = try job.transitioning(to: .blockedByQuota)
                job.blockedPool = blockedPool
                prepareAutomaticContinuation(for: &job, backup: currentProject.backupProfileID)
                try store.save(job)
                if job.automaticContinuation != nil {
                    directory.relinquish()
                    scheduleAutomaticContinuation(job.id)
                    return try chat(job.id)
                }
                throw Failure.quotaBlocked
            }
            try await server.checkConfiguration(cwd: project.path)
            var params: [String: JSON] = ["cwd": .string(project.path)]
            if let model = job.model, !model.isEmpty { params["model"] = .string(model) }
            if let id = prior?.threadID { params["threadId"] = .string(id) }
            let thread = try await server.request(prior == nil ? "thread/start" : "thread/resume", params, timeout: .seconds(45))
            var updated = try self.project(project.id)
            guard !stopping, let id = thread["thread"]["id"].string, !id.isEmpty,
                  job.threadID == nil || job.threadID == id,
                  thread["cwd"].string == project.path else { throw Failure.integrity }
            guard updated.path == project.path, updated.profileID == project.profileID else { throw Failure.conflict }
            if handoff != nil {
                guard try selectedProfile(in: updated) == profileID else { throw Failure.conflict }
            }
            if let prior, try store.progress(for: prior.id) == nil,
               var recovered = restoredProgress(thread["thread"]["turns"].array ?? [], cwd: project.path) {
                recovered.addUserUpdate(text)
                progress = recovered
                try store.save(progress, for: job.id)
            }
            job.threadID = id
            job.model = thread["model"].string ?? job.model
            job = try job.transitioning(to: .starting)
            try store.save(job)
            updated.lastOpened = .now
            try store.save(updated)
            let policy = thread["approvalPolicy"].string ?? thread["approvalPolicy"].object?.keys.sorted().first
            let sandbox = thread["sandbox"]["type"].string
            running[job.id] = Live(job: job, progress: progress, server: server, activity: activity, directory: directory,
                                   cwd: project.path, policy: policy, sandbox: sandbox)
            let result = try await server.request("turn/start", [
                "threadId": .string(id),
                "input": .array([.object(["type": .string("text"), "text": .string(text), "text_elements": .array([])])])
            ], timeout: .seconds(45))
            if var current = running[job.id] {
                guard let turnID = result["turn"]["id"].string,
                      current.job.turnID == nil || current.job.turnID == turnID else { throw Failure.integrity }
                current.job.turnID = turnID
                current.job = try current.job.transitioning(to: .running)
                try store.save(current.job)
                running[job.id] = current
            }
            return try chat(job.id)
        } catch {
            if let active = running.removeValue(forKey: job.id) {
                if let review = try? active.job.transitioning(to: .needsReview) {
                    try? store.save(review)
                    output[job.id] = state(active, job: review)
                }
                await runtimes.discard(profileID)
            } else if let current = try? store.job(job.id), current.phase == .queued || current.phase == .starting {
                try? store.save(current.transitioning(to: stopping ? .interrupted : .cancelled))
            }
            throw error
        }
    }

    private func prepareAutomaticContinuation(for job: inout Job, backup: UUID?) {
        guard let backup, backup != job.profileID else { return }
        job.automaticContinuation = AutomaticContinuation(profileID: backup)
    }

    package func recoverAutomaticContinuations() {
        guard let jobs = try? store.jobs() else { return }
        for job in jobs where job.canContinueOnAnotherProfile {
            if let pending = job.automaticContinuation, pending.failure == nil, (try? store.continuation(of: job.id)) == nil {
                scheduleAutomaticContinuation(job.id)
            }
        }
    }

    private func scheduleAutomaticContinuation(_ id: UUID) {
        guard !stopping, automaticTasks[id] == nil else { return }
        automaticTasks[id] = Task { [weak self] in
            guard let self else { return }
            await self.runAutomaticContinuation(id)
        }
    }

    private func runAutomaticContinuation(_ id: UUID) async {
        defer { automaticTasks[id] = nil }
        guard let source = try? store.job(id), let pending = source.automaticContinuation else { return }
        do {
            _ = try await continueTask(id, on: pending.profileID, automatically: true)
        } catch {
            guard !stopping, !Task.isCancelled, var current = try? store.job(id),
                  (try? store.continuation(of: id)) == nil else { return }
            current.automaticContinuation?.failure = error as? Failure ?? .unavailable
            try? store.save(current)
        }
    }

    private func state(_ live: Live, job: Job? = nil) -> ChatState {
        ChatState(job: job ?? live.job, text: live.output, cwd: live.cwd, approvalPolicy: live.policy,
                  sandbox: live.sandbox, approvals: approvals.values.map(\.display).filter { $0.jobID == live.job.id })
    }

    package func chat(_ id: UUID) throws -> ChatState {
        if let live = running[id] { return state(live) }
        let job = try store.job(id)
        var result = try output[id] ?? ChatState(job: job, text: "", cwd: project(job.projectID).path, approvals: [])
        result.job = job
        if let next = try store.continuation(of: id),
           job.automaticContinuation == nil || next.turnID != nil || next.phase == .needsReview {
            result.continuationID = next.id
        }
        return result
    }

    package func inspect(_ id: UUID) async throws -> ChatState {
        var job = try store.job(id)
        let turns = try await readHistory(for: job, cwd: project(job.projectID).path)
        job = try store.job(id)
        var view = try chat(id)
        let lines = turns.suffix(20).flatMap { turn in
            (turn["items"].array ?? []).compactMap { item -> String? in
                if item["type"].string == "agentMessage", let text = item["text"].string { return text }
                return userText(item)
            }
        }
        view.text = String(lines.joined(separator: "\n\n").suffix(160_000))
        if job.phase == .needsReview, !turns.contains(where: { $0["status"].string == "inProgress" }) {
            job.reconciledAt = .now
            try store.save(job)
            view.job = job
        }
        output[id] = view
        trimOutput()
        return view
    }

    private func readHistory(for job: Job, cwd: String) async throws -> [JSON] {
        guard let thread = job.threadID else { throw Failure.notFound }
        let lease = try FileLease(paths.activityLock(job.profileID), shared: true)
        defer { withExtendedLifetime(lease) {} }
        let (profile, server) = try await profiles.ready(job.profileID, fresh: true)
        guard profile.scope == job.workspace else { throw Failure.forbidden }
        let response = try await server.request("thread/read", ["threadId": .string(thread), "includeTurns": .bool(true)])
        guard response["thread"]["id"].string == thread,
              response["thread"]["cwd"].string == cwd else { throw Failure.integrity }
        return response["thread"]["turns"].array ?? []
    }

    private func userText(_ item: JSON) -> String? {
        guard item["type"].string == "userMessage" else { return nil }
        let text = (item["content"].array ?? []).compactMap { $0["text"].string }.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private func restoredProgress(_ turns: [JSON], cwd: String) -> TaskProgress? {
        var progress: TaskProgress?
        for turn in turns {
            for item in turn["items"].array ?? [] {
                if let text = userText(item) {
                    if progress == nil { progress = TaskProgress(cwd: cwd, objective: text) }
                    else { progress?.addUserUpdate(text) }
                } else if var journal = progress, recordProgress(item, in: &journal) {
                    progress = journal
                }
            }
        }
        return progress
    }

    private func recordProgress(_ item: JSON, in journal: inout TaskProgress) -> Bool {
        switch item["type"].string {
        case "agentMessage", "plan":
            guard let text = item["text"].string else { return false }
            journal.recordAgentNote(text)
        case "commandExecution":
            guard let command = item["command"].string else { return false }
            let result = item["exitCode"].int.map { "exit \($0)" } ?? item["status"].string ?? "outcome unknown"
            journal.record("Command (\(result))\n" + command)
        case "fileChange":
            let files = (item["changes"].array ?? []).compactMap { $0["path"].string }
            guard !files.isEmpty else { return false }
            journal.record("File changes (\(item["status"].string ?? "outcome unknown"))\n" + files.joined(separator: "\n"))
        default:
            return false
        }
        return true
    }

    package func acknowledge(_ id: UUID) throws -> Job {
        var job = try store.job(id)
        guard job.phase == .needsReview, let checked = job.reconciledAt, Date.now.timeIntervalSince(checked) < 900 else {
            throw Failure.unsafeResume
        }
        job = try job.transitioning(to: .interrupted)
        try store.save(job)
        return job
    }

    package func interrupt(_ id: UUID) async throws {
        guard let active = running[id], let threadID = active.job.threadID, let turnID = active.job.turnID else {
            throw Failure.notFound
        }
        _ = try await active.server.request("turn/interrupt", ["threadId": .string(threadID), "turnId": .string(turnID)], timeout: .seconds(5))
    }

    package func answer(_ id: UUID, accept: Bool) async throws {
        guard let pending = approvals.removeValue(forKey: id), running[pending.display.jobID] != nil else { throw Failure.notFound }
        if pending.method == "item/permissions/requestApproval" {
            guard !accept else { approvals[id] = pending; throw Failure.unsupported }
            try await pending.server.reply(to: pending.wireID, result: .object(["permissions": .object([:]), "scope": .string("turn")]))
        } else {
            try await pending.server.reply(to: pending.wireID, result: .object(["decision": .string(accept ? "accept" : "decline")]))
        }
    }

    package func handle(_ profile: UUID, _ event: RuntimeEvent) async {
        let threadID = event.params["threadId"].string
        let active = running.first { _, value in
            value.job.profileID == profile && value.job.threadID == threadID && value.server.generation == event.generation
        }
        if let requestID = event.requestID {
            if let (id, live) = active,
               ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval"].contains(event.method) {
                let detail = event.params["command"].string ?? event.params["reason"].string ??
                    event.params["grantRoot"].string ?? live.cwd
                let display = Approval(id: UUID(), jobID: id, kind: event.method, detail: String(detail.prefix(4000)))
                approvals[display.id] = PendingApproval(display: display, wireID: requestID, server: live.server, method: event.method)
            } else if let server = await runtimes.current(profile, generation: event.generation) {
                try? await server.reply(to: requestID, result: nil)
            }
            return
        }
        if event.method == "thread/tokenUsage/updated", let threadID,
           let profile = try? store.profile(profile), let scope = profile.scope,
           let threadJob = try? store.jobs(profileID: profile.id).first(where: { $0.threadID == threadID && $0.workspace == scope }) {
            let total = event.params["tokenUsage"]["total"]
            if let input = total["inputTokens"].int, let output = total["outputTokens"].int {
                try? store.record(UsageSample(source: .appServer, profileID: profile.id, model: threadJob.model, input: input, output: output),
                                  counter: [profile.id.uuidString, scope, threadID].joined(separator: "|"))
            }
        }
        guard let (id, current) = active else { return }
        var live = current
        let turn = event.params["turn"]
        let eventTurn = event.params["turnId"].string ?? turn["id"].string
        if let eventTurn, let actual = live.job.turnID, actual != eventTurn { return }
        switch event.method {
        case "turn/started":
            guard let eventTurn else { return }
            live.job.turnID = eventTurn
            if let changed = try? live.job.transitioning(to: .running) { live.job = changed }
            try? store.save(live.job)
            running[id] = live
        case "item/agentMessage/delta":
            live.output = String((live.output + (event.params["delta"].string ?? "")).suffix(160_000))
            running[id] = live
        case "item/completed":
            guard recordProgress(event.params["item"], in: &live.progress) else { return }
            try? store.save(live.progress, for: id)
            running[id] = live
        case "turn/plan/updated":
            let plan = event.params["plan"].array ?? []
            let next = plan.first { $0["status"].string != "completed" }
            let steps = plan.compactMap { item -> String? in
                guard let step = item["step"].string else { return nil }
                return "[\(item["status"].string ?? "pending")] " + step
            }
            live.progress.setPlan(steps, next: next?["step"].string)
            try? store.save(live.progress, for: id)
            running[id] = live
        case "turn/completed":
            let error = turn["error"]["codexErrorInfo"]
            let quota = error.string == "usageLimitExceeded" || error["usageLimitExceeded"] != .null
            let phase: JobPhase = switch turn["status"].string {
            case "completed": .completed
            case "interrupted": .interrupted
            case "failed" where quota: .needsReview
            case "failed": .failed
            default: .needsReview
            }
            live.job.turnID = live.job.turnID ?? eventTurn
            live.job.quotaSignal = quota ? true : nil
            guard var terminal = try? live.job.transitioning(to: phase) else { return }
            if quota, !live.output.isEmpty {
                live.progress.recordAgentNote("Last streamed response before the quota error\n" + String(live.output.suffix(1800)))
                try? store.save(live.progress, for: id)
            }
            if phase == .needsReview, quota {
                prepareAutomaticContinuation(for: &terminal, backup: (try? project(terminal.projectID))?.backupProfileID)
            }
            try? store.save(terminal)
            running[id] = nil
            approvals = approvals.filter { $0.value.display.jobID != id }
            output[id] = state(live, job: terminal)
            trimOutput()
            if terminal.automaticContinuation != nil {
                live.directory.relinquish()
                scheduleAutomaticContinuation(id)
            }
            if quota, let refresh = quotaNeeded {
                // App Server events are consumed in order. A refresh does not block the reader.
                Task { await refresh(profile) }
            }
        default: break
        }
    }

    private func trimOutput() {
        if output.count > 30 {
            for id in output.values.sorted(by: { $0.job.updatedAt < $1.job.updatedAt }).prefix(output.count - 30).map(\.job.id) {
                output[id] = nil
            }
        }
    }

    package func disconnected(_ profile: UUID, generation: UUID) {
        for (id, live) in running where live.job.profileID == profile && live.server.generation == generation {
            if let review = try? live.job.transitioning(to: .needsReview) {
                try? store.save(review)
                output[id] = state(live, job: review)
            }
            running[id] = nil
            approvals = approvals.filter { $0.value.display.jobID != id }
        }
        trimOutput()
    }

    private func blockingPool(for job: Job, snapshot: QuotaSnapshot) -> String? {
        snapshot.pools.first { pool in
            snapshot.verifiedBlock(in: pool, at: .now) &&
                (pool.id == "codex" || (job.model != nil && (pool.modelSlug == job.model || pool.id == job.model)))
        }?.id
    }

    package func quota(_ snapshot: QuotaSnapshot) async {
        guard !stopping, snapshot.confirmed, let origin = try? store.profile(snapshot.profileID),
              origin.scope == snapshot.scope, let jobs = try? store.jobs(profileID: origin.id) else { return }
        for var job in jobs where job.workspace == snapshot.scope {
            if job.phase == .blockedByQuota, snapshot.recovered(at: .now) {
                if let refreshed = try? job.transitioning(to: job.turnID == nil ? .interrupted : .needsReview) {
                    try? store.save(refreshed)
                }
            } else if job.phase == .needsReview, job.quotaSignal == true, let pool = blockingPool(for: job, snapshot: snapshot),
                      let blocked = try? job.transitioning(to: .blockedByQuota) {
                job = blocked
                job.blockedPool = pool
                try? store.save(job)
            }
        }
        guard let pool = snapshot.pools.first(where: { $0.id == "codex" && snapshot.verifiedBlock(in: $0, at: .now) }),
              let view = try? store.view() else { return }
        let associated = Set(jobs.filter { $0.workspace == snapshot.scope }.map(\.projectID))
        for rule in view.settings.rules where rule.mode != .off && !associated.contains(rule.projectID) {
            guard let project = view.projects.first(where: { $0.id == rule.projectID }), project.profileID == nil,
                  let previous = try? store.selection(rule.target, projectID: project.id),
                  let global = try? store.selection(rule.target),
                  (previous.profileID ?? global.profileID) == origin.id else { continue }
            let key = selectionKey(rule.target, project: project.id)
            let globalKey = selectionKey(rule.target)
            guard !manualPending.contains(key), !manualPending.contains(globalKey) else { continue }
            let token = manualGeneration[key] ?? 0
            let globalToken = manualGeneration[globalKey] ?? 0
            let window = pool.windows.compactMap(\.resetsAt).max().map { String(Int($0.timeIntervalSince1970)) } ?? "undated"
            let dedupe = [rule.target.rawValue, project.id.uuidString, origin.id.uuidString, snapshot.scope, pool.id, window].joined(separator: "|")
            let decision = try? ruleDecision(rule, origin: origin, project: project, profiles: view.profiles)
            guard let candidate = decision?.chosen else {
                _ = try? store.event(SwitchEvent(target: rule.target, projectID: project.id, previousID: origin.id,
                                                  profileID: nil, reason: .noCandidate), dedupe: dedupe + "|noCandidate")
                continue
            }
            if rule.mode == .suggest {
                _ = try? store.event(SwitchEvent(target: rule.target, projectID: project.id, previousID: origin.id,
                                                  profileID: candidate, reason: .suggested), dedupe: dedupe)
                continue
            }
            do {
                let lease = try FileLease(paths.activityLock(candidate), shared: true)
                defer { withExtendedLifetime(lease) {} }
                let (prepared, _) = try await profiles.ready(candidate)
                guard !stopping, manualGeneration[key] ?? 0 == token, manualGeneration[globalKey] ?? 0 == globalToken,
                      !manualPending.contains(key), !manualPending.contains(globalKey),
                      try self.project(project.id).profileID == nil,
                      rule.target != .cli || prepared.multiWorkspaceHome != true,
                      try store.settings().rules.contains(rule) else { continue }
                let next = try store.switchSelection(rule.target, projectID: project.id, to: prepared.id, expected: previous.generation,
                                                     globalGeneration: global.generation, dedupe: dedupe)
                if next.generation > previous.generation { await changed?(prepared) }
            } catch {
                _ = try? store.event(SwitchEvent(target: rule.target, projectID: project.id, previousID: origin.id,
                                                 profileID: candidate, reason: .failed), dedupe: dedupe + "|failed")
            }
        }
    }

    package func ruleDecision(_ rule: Rule, origin: Profile, project: Project, profiles: [Profile]) throws -> RuleDecision {
        let snapshots = try profiles.compactMap { profile in
            try store.confirmedSnapshot(for: profile).map { (profile.id, $0) }
        }
        return RuleDecision.evaluate(rule, origin: origin, project: project, profiles: profiles,
                                     snapshots: Dictionary(uniqueKeysWithValues: snapshots))
    }

    package func stop() async {
        stopping = true
        let continuations = Array(automaticTasks.values)
        for task in continuations { task.cancel() }
        for task in continuations { await task.value }
        let active = Array(running.keys)
        await withTaskGroup(of: Void.self) { group in
            for id in active { group.addTask { try? await self.interrupt(id) } }
        }
        for (id, live) in running {
            if let closing = try? live.job.transitioning(to: .needsReview) { try? store.save(closing) }
            running[id] = nil
        }
        approvals.removeAll()
    }
}
