import AppKit
import CodexRuntime
import Domain
import Foundation
import Gateway
import Observation
import ProfileService
import SessionCoordinator
import Storage
import SwitchboardCore

enum Section: String, CaseIterable, Identifiable {
    case overview, accounts, projects, rules, gateway, activity, settings
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .accounts: "person.crop.rectangle.stack"
        case .projects: "folder"
        case .rules: "point.topleft.down.to.point.bottomright.curvepath"
        case .gateway: "network"
        case .activity: "chart.bar.xaxis"
        case .settings: "gearshape"
        }
    }

    var name: Word {
        switch self {
        case .overview: .init("Overview", "Обзор")
        case .accounts: .init("Accounts", "Аккаунты")
        case .projects: .init("Projects", "Проекты")
        case .rules: .init("Rules", "Правила")
        case .gateway: .init("API gateway", "API-шлюз")
        case .activity: .init("Activity", "Статистика")
        case .settings: .init("Settings", "Настройки")
        }
    }
}

struct Word {
    let en: String
    let ru: String
    init(_ en: String, _ ru: String) { self.en = en; self.ru = ru }
}

enum Modal: Identifiable {
    case add, palette, edit(UUID), login(UUID), api(UUID), modelRouting(UUID), workspace(UUID), client, clientEdit(UUID), rotateKey(UUID), backup, diagnostics, integrations, about
    case projectFolder(Target?)
    var id: String {
        switch self {
        case .add: "add"
        case .palette: "palette"
        case .edit(let id): "edit-" + id.uuidString
        case .login(let id): "login-" + id.uuidString
        case .api(let id): "api-" + id.uuidString
        case .modelRouting(let id): "model-routing-" + id.uuidString
        case .workspace(let id): "workspace-" + id.uuidString
        case .projectFolder: "project-folder"
        case .client: "client"
        case .clientEdit(let id): "client-edit-" + id.uuidString
        case .rotateKey(let id): "client-rotate-" + id.uuidString
        case .backup: "backup"
        case .diagnostics: "diagnostics"
        case .integrations: "integrations"
        case .about: "about"
        }
    }
}

@Observable
final class AppModel {
    var section: Section = .overview
    var sheet: Modal?
    var workspace = WorkspaceView()
    var status: ServiceStatus?
    var runtime: RuntimeBinary?
    var runtimeFailure: Failure?
    var issue: String?
    var message: String?
    var loading = false
    var refreshing = false
    var openingClient = false
    var selectedFor = Target.embedded
    var inspectedProfileID: UUID?
    var projectID: UUID?
    var jobID: UUID?
    var chat: ChatState?
    var demo: DemoScenario?
    var localeChoice: String {
        didSet { UserDefaults.standard.set(localeChoice, forKey: AppLanguage.preferenceKey) }
    }

    private var connection: Connection?
    private var loadingConnection = false
    private var refreshGeneration = 0
    private var seededAt = Date()
    private let profileCount: Int

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        if let position = arguments.firstIndex(of: "--demo-count"),
           arguments.indices.contains(position + 1), let count = Int(arguments[position + 1]) {
            profileCount = count
        } else { profileCount = 3 }
        let requested: String?
        if let position = arguments.firstIndex(of: "--language"), arguments.indices.contains(position + 1) {
            requested = AppLanguage(rawValue: arguments[position + 1])?.rawValue
        } else { requested = nil }
        let preference = requested ?? UserDefaults.standard.string(forKey: AppLanguage.preferenceKey)
        localeChoice = arguments.contains("--english") ? "en" : preference == "system" ? "system" : AppLanguage.resolve(preference).rawValue
        if arguments.contains("--demo") {
            demo = .nearLimit
            workspace = Demo.view(.nearLimit, now: seededAt, count: profileCount)
        }
    }

    var language: AppLanguage { AppLanguage.resolve(localeChoice) }

    func t(_ en: String, _ ru: String) -> String { language.text(en, ru) }
    func t(_ word: Word) -> String { t(word.en, word.ru) }

    var active: Profile? {
        guard let id = workspace.targets[selectedFor.rawValue]?.profileID else { return nil }
        return workspace.profiles.first { $0.id == id && !$0.archived }
    }

    var visibleProfiles: [Profile] {
        workspace.profiles.filter { !$0.archived }.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func needsAttention(_ profile: Profile, at now: Date = .now) -> Bool {
        let state = workspace.snapshots[profile.id]?.state(at: now, threshold: workspace.settings.warningPercent)
        return profile.authorization != .connected || profile.availability == .denied || profile.availability == .offline ||
            profile.problem != nil || [.warning, .exhausted, .stale].contains(state)
    }

    func selection(_ target: Target, project: Project? = nil) -> Profile? {
        let general = workspace.targets[target.rawValue]
        let scoped = project.flatMap { workspace.targets[target.rawValue + ":" + $0.id.uuidString] }
        let scopedID = if let scoped, scoped.automated,
                          let date = general?.changedAt, date > (scoped.changedAt ?? .distantPast) { nil as UUID? }
        else { scoped?.profileID }
        guard let id = project?.profileID ?? scopedID ?? general?.profileID else { return nil }
        return visibleProfiles.first { $0.id == id }
    }

    func refresh() async {
        guard demo == nil else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        do {
            let client = try await attach()
            let data = try await client.send(.overview, timeout: 3).decoded(WorkspaceView.self)
            let current = try await client.send(.status, timeout: 3).decoded(ServiceStatus.self)
            guard demo == nil, generation == refreshGeneration else { return }
            workspace = data
            status = current
        } catch Failure.busy {
            // A launch agent may be taking over the owner lease.
        } catch is IPCUnavailable {
            if generation == refreshGeneration { connection = nil }
        } catch {
            if !Task.isCancelled, generation == refreshGeneration { show(error) }
        }
    }

    private func attach() async throws -> Connection {
        if let connection { return connection }
        guard !loadingConnection else { throw Failure.busy }
        loadingConnection = true
        defer { loadingConnection = false }
        let result = try await Connection.attach(paths: WorkspacePaths(), mode: .gui, notice: Notifications.deliver)
        connection = result
        if result.ownsProcess {
            Task { [weak self] in
                await result.waitForStop()
                guard let self, self.connection?.ownsProcess == true else { return }
                await result.stopLocal()
                self.connection = nil
            }
        }
        return result
    }

    func run() async {
        loading = demo == nil
        await refresh()
        loading = false
        if demo == nil {
            await findRuntime()
        }
        async let quotaUpdates: Void = watchQuotas()
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await refresh()
        }
        await quotaUpdates
    }

    private func watchQuotas() async {
        var revision: String?
        while !Task.isCancelled {
            if demo == nil {
                do {
                    let value = try await call(.watchQuotas, ["after": revision.map(JSON.string) ?? .null], timeout: 16)
                    if Task.isCancelled { return }
                    guard let current = value.string else { throw Failure.incompatible }
                    if current != revision {
                        revision = current
                        await refresh()
                    }
                    continue
                } catch {
                    // Older running owners still support periodic workspace refreshes.
                }
            }
            revision = nil
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }

    func wake() {
        guard demo == nil else { return }
        Task { _ = try? await call(.wake, timeout: 120); await refresh() }
    }

    func findRuntime() async {
        guard demo == nil else { return }
        do {
            runtime = try await RuntimeDiscovery.locate(explicit: workspace.settings.executable)
            runtimeFailure = nil
        } catch {
            runtime = nil
            runtimeFailure = error as? Failure ?? .incompatible
        }
    }

    func selectDemo(_ scenario: DemoScenario) {
        refreshGeneration += 1
        seededAt = .now
        workspace = Demo.view(scenario, now: seededAt, count: profileCount)
        demo = scenario
        inspectedProfileID = nil
        status = nil
        projectID = nil
        jobID = nil
        chat = nil
        issue = nil
        message = nil
    }

    func leaveDemo() {
        demo = nil
        inspectedProfileID = nil
        workspace = WorkspaceView()
        projectID = nil
        chat = nil
        issue = nil
        message = nil
        Task { await refresh(); await findRuntime() }
    }

    func showAccount(_ id: UUID) {
        inspectedProfileID = id
        section = .accounts
    }

    func choose(_ profile: Profile, launch: Bool = true) {
        if demo != nil {
            let before = workspace.targets[selectedFor.rawValue]
            guard before?.profileID != profile.id else { return }
            workspace.targets[selectedFor.rawValue] = Selection(profileID: profile.id, previousID: before?.profileID,
                                                               generation: (before?.generation ?? 0) + 1, changedAt: .now)
            let event = SwitchEvent(target: selectedFor, previousID: before?.profileID, profileID: profile.id, reason: .manual)
            workspace.events.insert(event, at: 0)
            return
        }
        let target = selectedFor
        let opensClient = launch && (target == .cli || target == .desktop)
        guard !openingClient else { return }
        if opensClient { openingClient = true }
        perform(profile: profile) {
            defer { if opensClient { self.openingClient = false } }
            let desktop = if opensClient && target == .desktop { try await DesktopLauncher.applicationURL() } else { nil as URL? }
            _ = try await self.call(.select, ["id": self.id(profile.id), "target": .string(target.rawValue),
                                              "prepareDesktop": .bool(desktop != nil)])
            if let desktop { try await DesktopLauncher.open(desktop, profileID: profile.id) }
            if opensClient && target == .cli { try await self.openCLI(profileID: profile.id) }
            self.message = self.t("Default updated · ", "Профиль по умолчанию обновлён · ") + self.targetName(target) +
                " · " + (profile.workspace ?? profile.name)
        }
    }

    func refreshQuotas(_ ids: Set<UUID>? = nil) {
        guard !refreshing else { return }
        if demo != nil {
            issue = nil
            message = t("The offline demo uses sample quota data.", "В офлайн-демо используются тестовые данные квот.")
            return
        }
        let fields: [String: JSON] = if let ids { ["ids": JSON.array(ids.map(id))] } else { [:] }
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let value = try await call(.refreshAll, fields, timeout: 150)
                await refresh()
                let result = value.object ?? [:]
                let successes = result.values.filter { value in QuotaSnapshot.State(rawValue: value.string ?? "") != nil }.count
                message = t("Quota updated for ", "Обновлены квоты для ") + String(successes) + "/" + String(result.count)
            } catch { show(error) }
        }
    }

    func call(_ op: SwitchboardCore.Operation, _ fields: [String: JSON] = [:], timeout: TimeInterval = 30) async throws -> JSON {
        try await call(op, payload: .object(fields), timeout: timeout)
    }

    func call(_ op: SwitchboardCore.Operation, payload: JSON, timeout: TimeInterval = 30) async throws -> JSON {
        guard demo == nil else { throw Failure.unsupported }
        let client = try await attach()
        return try await client.send(op, payload, timeout: timeout)
    }

    func perform(profile: Profile? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        issue = nil
        message = nil
        Task {
            do { try await action(); await refresh() }
            catch { show(error, profile: profile); await refresh() }
        }
    }

    func show(_ error: any Error, profile: Profile? = nil) {
        if error is CancellationError { return }
        let value = error as? Failure ?? (error is IPCUnavailable ? .unavailable : .integrity)
        issue = (profile.map { $0.name + " · " } ?? "") + failure(value)
    }

    func id(_ value: UUID) -> JSON { .string(value.uuidString) }

    func save(_ preferences: Settings) {
        let expected = workspace.settings
        if demo != nil { workspace.settings = preferences; return }
        perform {
            _ = try await self.call(.settings, ["settings": JSON.encode(preferences), "expected": JSON.encode(expected)], timeout: 50)
            await self.refresh()
            await self.findRuntime()
        }
    }

    func terminate() async { await connection?.stopLocal() }

    func relinquish() async {
        await connection?.stopLocal()
        connection = nil
    }

    func setProject(_ project: Project) {
        projectID = project.id
        jobID = nil
        chat = nil
        section = .projects
    }

    func openProject(_ project: Project, target: Target?) {
        if target == .cli && demo == nil { launchCLI(project) }
        else { setProject(project) }
    }

    func addProject(openIn target: Target? = nil) {
        if demo != nil {
            if let project = workspace.projects.first { openProject(project, target: target) }
        } else {
            sheet = .projectFolder(target)
        }
    }

    func registerProject(_ folder: URL) async throws -> Project {
        if let existing = workspace.projects.first(where: { $0.path == folder.path }) { return existing }
        let value = Project(name: folder.lastPathComponent, path: folder.path)
        let project = try await call(.project, payload: JSON.encode(value)).decoded(Project.self)
        if !workspace.projects.contains(where: { $0.id == project.id }) { workspace.projects.append(project) }
        return project
    }

    var cliHelper: URL? {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/codex-switchboard")
        let current = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("codex-switchboard")
        return [helper, current].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func launchCLI(_ project: Project) {
        guard demo == nil, !openingClient else { return }
        openingClient = true
        perform {
            defer { self.openingClient = false }
            try await self.openCLI(project: project)
        }
    }

    private func openCLI(project: Project? = nil, profileID: UUID? = nil) async throws {
        guard let binary = cliHelper else { throw Failure.notFound }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var request: [String: JSON] = ["cwd": .string(home), "preflight": .bool(true)]
        if let project { request["project"] = id(project.id) }
        if let profileID { request["id"] = id(profileID) }
        _ = try await call(.prepareCLI, request)

        let paths = try WorkspacePaths()
        let directory = try SecureFiles.directory(paths.root.appendingPathComponent("Launchers", isDirectory: true))
        let launcher = directory.appendingPathComponent(UUID().uuidString + ".command")
        var arguments = [binary.path, "run"]
        if let project { arguments += ["--project", project.id.uuidString] }
        if let profileID { arguments += ["--profile", profileID.uuidString] }
        let script = "#!/bin/bash\n/bin/rm -f -- \"$0\"\n" +
            "export SWITCHBOARD_HOME=" + shell(paths.root.path) + "\n" +
            "cd -- " + shell(home) + " || exit 1\n" +
            "exec " + arguments.map(shell).joined(separator: " ") + "\n"
        try SecureFiles.writeAtomically(Data(script.utf8), to: launcher, permissions: 0o700, creatingOnly: true)
        guard NSWorkspace.shared.open(launcher) else {
            try? FileManager.default.removeItem(at: launcher)
            throw Failure.unavailable
        }
    }

    private func shell(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    func targetName(_ target: Target) -> String {
        switch target {
        case .embedded: t("Built-in", "Встроенный")
        case .cli: "CLI"
        case .ide: "IDE"
        case .desktop: "Codex Desktop"
        case .api: "API"
        }
    }

    func billing(_ kind: ProfileKind) -> String {
        switch kind {
        case .chatGPT: "ChatGPT"
        case .openAI: "OpenAI API"
        case .organization: t("Organization API", "API организации")
        }
    }

    func failure(_ value: Failure) -> String {
        let russian: String = switch value {
        case .invalidInput: "Проверьте введённые значения и повторите."
        case .notFound: "Объект не найден. Проверьте путь или обновите список."
        case .conflict: "Данные изменились. Обновите список и повторите."
        case .unavailable: "Сервис временно недоступен. Проверьте соединение и повторите."
        case .incompatible: "В выбранной версии Codex отсутствует нужный контракт App Server."
        case .authentication: "Войдите в выбранный профиль и подтвердите аккаунт."
        case .forbidden: "Действие недоступно для этого профиля или рабочего пространства."
        case .timeout: "Время ожидания истекло. Проверьте соединение и повторите."
        case .transport: "Соединение прервано. Проверьте Codex и сеть."
        case .keychain: "Разблокируйте Связку ключей macOS и повторите."
        case .integrity: "Не удалось проверить хранилище или изоляцию Codex."
        case .busy: "Профиль или проект занят другой операцией."
        case .unsafeResume: "Просмотрите историю чата и изменения проекта перед продолжением."
        case .quotaBlocked: "Дождитесь подтверждения восстановления квоты исходного профиля."
        case .cancelled: "Действие отменено."
        case .unsupported: "Действие недоступно в выбранной конфигурации."
        }
        return t(value.errorDescription ?? value.rawValue, russian)
    }
}
