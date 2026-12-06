import AppKit
import CodexRuntime
import CryptoKit
import Domain
import ServiceManagement
import Storage
import SwiftUI
import SwitchboardCore
import UserNotifications

struct Preferences: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @AppStorage("switchboard-appearance") private var theme = "system"
    @AppStorage("switchboard-update-channel") private var updateChannel = "stable"
    @AppStorage("switchboard-automatic-updates") private var autoUpdate = true
    @State private var pending = Settings()
    @State private var quiet = ""
    @State private var proxy = ""
    @State private var proxyPort = ""
    @State private var agentStatus = SMAppService.Status.notRegistered
    @State private var clearing = false
    @State private var updateText = ""
    @State private var download: ReleaseManifest?
    @State private var updating = false
    @State private var ide = ""
    @State private var shellInstalled = false
    @State private var editingShell = false

    private let agent = SMAppService.agent(plistName: "app.codexswitchboard.owner.plist")

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: model.t("Settings", "Настройки"), detail: model.t("Appearance, runtime and local services.", "Внешний вид, Codex и локальные службы.")) {
                HStack(spacing: 8) {
                    Button(model.t("Diagnostics", "Диагностика")) { model.sheet = .diagnostics }
                        .buttonStyle(WorkButtonStyle())
                    Button(model.t("Save preferences", "Сохранить настройки")) { save() }
                        .buttonStyle(WorkButtonStyle(kind: .primary))
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(Theme.pageInset)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.spacing) {
                    appearance
                    runtime
                    monitoring
                    networking
                    storage
                    updates
                    Button(model.t("About", "О приложении")) { model.sheet = .about }
                        .buttonStyle(WorkButtonStyle(kind: .quiet))
                }
                .padding([.horizontal, .bottom], Theme.pageInset)
            }
        }
        .onAppear {
            resetDraft()
            agentStatus = agent.status
            if model.demo == nil {
                shellInstalled = (try? ShellIntegration(paths: WorkspacePaths()).isInstalled()) == true
            }
        }
        .confirmationDialog(model.t("Clear local activity history?", "Очистить локальную историю?"), isPresented: $clearing) {
            Button(model.t("Clear history", "Очистить историю"), role: .destructive) {
                model.perform { _ = try await model.call(.clearLogs) }
            }
        }
        .accessibilityIdentifier("settings")
    }

    private var appearance: some View {
        settingsPanel(model.t("Appearance and input", "Вид и управление")) {
            Picker(model.t("Appearance", "Внешний вид"), selection: $theme) {
                Text(model.t("System", "Системный")).tag("system")
                Text(model.t("Light", "Светлый")).tag("light")
                Text(model.t("Dark", "Тёмный")).tag("dark")
            }.pickerStyle(.segmented)
            Picker(model.t("Language", "Язык"), selection: Bindable(model).localeChoice) {
                Text(model.t("System", "Системный")).tag("system")
                ForEach(AppLanguage.allCases, id: \.rawValue) { language in
                    Text(language.title).tag(language.rawValue)
                }
            }
            .accessibilityIdentifier("app-language")
            Toggle(model.t("Select profile when a swipe ends", "Переключать профиль по завершении свайпа"), isOn: $pending.swipeSelect)
            if model.demo == nil {
                Button(model.t("Open offline demo", "Открыть офлайн-демо")) { model.selectDemo(.nearLimit); model.section = .overview }
            }
        }
    }

    private var runtime: some View {
        settingsPanel(model.t("Codex and launch targets", "Codex и цели запуска")) {
            if let runtime = model.runtime {
                HStack {
                    Label(runtime.version + " · " + runtime.architectures.joined(separator: ", "), systemImage: "checkmark.circle")
                        .foregroundStyle(Theme.good)
                    Spacer()
                    Button(model.t("Locate again", "Проверить снова")) { Task { await model.findRuntime() } }
                }
                Text(runtime.path).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            } else {
                Label(model.t("Codex runtime unavailable", "Codex недоступен"), systemImage: "terminal")
                if let failure = model.runtimeFailure { Text(model.failure(failure)).font(.caption).foregroundStyle(.secondary) }
            }
            if let selected = pending.executable { LabeledContent(model.t("Selected path", "Выбранный путь"), value: selected).font(.caption) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { runtimeActions }
                VStack(alignment: .leading, spacing: 8) { runtimeActions }
            }
            if !ide.isEmpty { Text(ide).font(.caption).foregroundStyle(.secondary) }
            Toggle(model.t("Enable experimental workspace switching", "Экспериментальный выбор пространства"), isOn: $pending.experimentalWorkspaces)
            Text(model.t("Built-in Codex, Desktop and CLI have separate defaults. Selecting a profile opens Desktop or Terminal for that target.",
                         "У встроенного Codex, Desktop и CLI разные профили по умолчанию. Выбор профиля открывает Desktop или терминал для этой цели."))
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            SectionTitle(title: model.t("Codex in Terminal", "Codex в терминале"))
            Text(model.t("Connect zsh so new codex commands use the CLI profile selected here. Reopen Terminal after connecting or removing the integration.",
                         "Подключите zsh, чтобы новые команды codex использовали выбранный здесь профиль CLI. Переоткройте терминал после подключения или отключения."))
                .font(.caption).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button(shellInstalled ? model.t("Remove zsh integration", "Отключить интеграцию zsh") :
                   model.t("Connect codex in zsh", "Подключить codex в zsh")) { editShell() }
                .buttonStyle(WorkButtonStyle())
                .disabled(model.demo != nil || editingShell)
        }
    }

    private func editShell() {
        let remove = shellInstalled
        let helper = model.cliHelper
        editingShell = true
        Task {
            defer { editingShell = false }
            do {
                try await Task.detached {
                    let integration = try ShellIntegration(paths: WorkspacePaths())
                    if remove { try integration.remove() }
                    else if let helper { try integration.install(helper: helper) }
                    else { throw Failure.notFound }
                }.value
                shellInstalled = !remove
                model.issue = nil
                model.message = remove ? model.t("zsh integration removed.", "Интеграция zsh отключена.") :
                    model.t("Codex connected in zsh. Open a new Terminal window.", "Codex подключён в zsh. Откройте новое окно терминала.")
            } catch { model.show(error) }
        }
    }

    @ViewBuilder private var runtimeActions: some View {
        Button(model.t("Choose binary…", "Выбрать бинарник…")) { chooseBinary() }
        Button(model.t("Automatic discovery", "Автоопределение")) { pending.executable = nil }
        Button(model.t("Check VS Code extension", "Проверить расширение VS Code")) { checkIDE() }.disabled(model.demo != nil)
    }

    private var monitoring: some View {
        settingsPanel(model.t("Background and notifications", "Фоновые обновления и уведомления")) {
            Toggle(model.t("Monitor connected profiles", "Отслеживать подключённые профили"), isOn: $pending.monitor)
            Toggle(model.t("Send macOS notifications", "Отправлять уведомления macOS"), isOn: $pending.notifications)
            Stepper(model.t("Warning threshold", "Порог предупреждения") + " · \(pending.warningPercent)%",
                    value: $pending.warningPercent, in: 1...100)
            TextField(model.t("Quiet hours, comma-separated (0–23)", "Тихие часы через запятую (0–23)"), text: $quiet)
                .textFieldStyle(.roundedBorder)
            Divider()
            HStack {
                Text(model.t("Owner", "Владелец") + " · " + ownerStatus)
                Spacer()
                Button(agentStatus == .enabled || agentStatus == .requiresApproval ?
                       model.t("Disable launch at login", "Выключить запуск при входе") :
                        model.t("Enable launch at login", "Включить запуск при входе")) { changeAgent() }
                    .disabled(model.demo != nil)
            }
            if agentStatus == .requiresApproval {
                Button(model.t("Open Login Items", "Открыть объекты входа")) { SMAppService.openSystemSettingsLoginItems() }
            }
        }
    }

    private var networking: some View {
        settingsPanel(model.t("Corporate API proxy", "Корпоративный прокси API")) {
            Text(model.t("Leave the host empty to use the macOS static HTTPS proxy settings.", "Пустой сервер использует системную настройку статического HTTPS-прокси."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(model.t("Proxy host", "Сервер прокси"), text: $proxy)
                TextField(model.t("Port", "Порт"), text: $proxyPort).frame(width: 76)
            }.textFieldStyle(.roundedBorder)
            HStack {
                Text(pending.proxyCA ?? model.t("System certificate authorities", "Системные центры сертификации")).font(.caption).lineLimit(1)
                Spacer()
                Button(model.t("Choose CA…", "Выбрать CA…")) { chooseCA() }
                if pending.proxyCA != nil { Button(model.t("System CA", "Системные CA")) { pending.proxyCA = nil } }
            }
        }
    }

    private var storage: some View {
        settingsPanel(model.t("Local data and backups", "Локальные данные и резервные копии")) {
            Stepper(model.t("Activity retention", "Хранение активности") + " · \(pending.retentionDays) " + model.t("days", "дн."),
                    value: $pending.retentionDays, in: 1...365)
            HStack {
                Button(model.t("Backup and restore", "Бэкап и восстановление")) { model.sheet = .backup }.disabled(model.demo != nil)
                Button(model.t("Clear activity…", "Очистить активность…"), role: .destructive) { clearing = true }.disabled(model.demo != nil)
            }
        }
    }

    private var updates: some View {
        settingsPanel(model.t("Updates", "Обновления")) {
            Toggle(model.t("Check for signed updates automatically", "Автоматически проверять подписанные обновления"), isOn: $autoUpdate)
                .disabled(!Updates.isConfigured)
            HStack {
                Picker(model.t("Channel", "Канал"), selection: $updateChannel) {
                    Text(model.t("Stable", "Стабильный")).tag("stable")
                    Text(model.t("Beta", "Бета")).tag("beta")
                }.pickerStyle(.segmented).frame(maxWidth: 205)
                Spacer()
                Button(model.t("Check for updates", "Проверить обновления")) { checkUpdate() }.disabled(updating || model.demo != nil)
            }
            if !updateText.isEmpty { Text(updateText).font(.caption).foregroundStyle(.secondary) }
            else if !Updates.isConfigured {
                Text(model.t("This build has no signed update feed.", "У этой сборки нет подписанного канала обновлений."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let download {
                Button(model.t("Download verified disk image", "Скачать проверенный образ")) { getUpdate(download) }.disabled(updating)
            }
        }
    }

    private var ownerStatus: String {
        if agentStatus == .requiresApproval { return model.t("macOS approval required", "Требуется разрешение macOS") }
        guard let status = model.status else { return model.t("offline", "выключен") }
        let label: String = switch status.mode {
        case .gui: model.t("App", "Приложение")
        case .loginAgent: model.t("Login agent", "Служба входа")
        case .backgroundCLI: model.t("CLI background service", "Фоновая служба CLI")
        case .foregroundCLI: "CLI"
        }
        return label + " · PID \(status.pid)"
    }

    private func settingsPanel<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        let fields = VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(Theme.spacing)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface(scheme), in: RoundedRectangle(cornerRadius: Theme.panelRadius))

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: Theme.spacing) {
                SectionTitle(title: title).frame(width: 158, alignment: .leading).padding(.top, Theme.spacing)
                fields.frame(minWidth: 384)
            }
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(title: title)
                fields
            }
        }
        .padding(.bottom, Theme.spacing)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.border(scheme)).frame(height: 1).accessibilityHidden(true)
        }
    }

    private func resetDraft() {
        pending = model.workspace.settings
        quiet = pending.quietHours.map(String.init).joined(separator: ", ")
        proxy = pending.proxyHost ?? ""
        proxyPort = pending.proxyPort.map(String.init) ?? ""
    }

    private func save() {
        let tokens = split(quiet)
        pending.quietHours = tokens.compactMap(Int.init)
        guard pending.quietHours.count == tokens.count else { model.show(Failure.invalidInput); return }
        pending.proxyHost = proxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : proxy
        pending.proxyPort = pending.proxyHost == nil ? nil : Int(proxyPort)
        if pending.proxyHost != nil, pending.proxyPort == nil { model.show(Failure.invalidInput); return }
        let settings = pending
        if settings.notifications, model.demo == nil, Bundle.main.bundleURL.pathExtension == "app" {
            Task {
                let allowed = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
                if allowed { model.save(settings) }
                else { model.issue = model.t("Enable notifications for Codex Switchboard in System Settings.", "Разрешите уведомления Codex Switchboard в системных настройках.") }
            }
        } else { model.save(settings) }
    }

    private func chooseBinary() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pending.executable = url.resolvingSymlinksInPath().path
    }

    private func chooseCA() {
        let panel = NSOpenPanel()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pending.proxyCA = url.path
    }

    private func changeAgent() {
        let enabled = agentStatus == .enabled || agentStatus == .requiresApproval
        model.perform {
            guard !model.workspace.jobs.contains(where: { $0.phase.holdsProject }), model.status?.gateway.port == nil,
                  enabled || model.status?.mode != .backgroundCLI else { throw Failure.busy }
            if enabled { try await agent.unregister() }
            else {
                await model.relinquish()
                try agent.register()
                try await Task.sleep(for: .milliseconds(500))
            }
            agentStatus = agent.status
        }
    }

    private func checkIDE() {
        Task {
            let root = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode")
            guard let root else { ide = model.t("VS Code was not found.", "VS Code не найден."); return }
            let binary = root.appendingPathComponent("Contents/Resources/app/bin/code")
            let installed = try? await Command.capture(binary.path, ["--list-extensions", "--show-versions"], timeout: 8)
            let extensionVersion = installed?.split(whereSeparator: \.isNewline).first(where: { $0.lowercased().hasPrefix("openai.chatgpt@") })
            ide = (extensionVersion.map(String.init) ?? model.t("Codex extension version unavailable", "Версия расширения Codex недоступна")) +
                " · " + model.t("Profile isolation is unverified. Confirm the login inside VS Code.", "Изоляция не подтверждена. Проверьте вход в VS Code.")
        }
    }

    private func checkUpdate() {
        updating = true
        download = nil
        Task {
            defer { updating = false }
            do {
                download = try await Updates.check(channel: updateChannel)
                updateText = download.map { model.t("Verified release ", "Проверенный релиз ") + $0.version } ??
                    model.t("You are up to date.", "Установлена актуальная версия.")
            } catch {
                updateText = Updates.isConfigured ? model.t("No valid signed release was received.", "Не удалось получить подписанный релиз.") :
                    model.t("This build has no signed update feed.", "У этой сборки нет подписанного канала обновлений.")
            }
        }
    }

    private func getUpdate(_ release: ReleaseManifest) {
        updating = true
        Task {
            defer { updating = false }
            do {
                let url = try await Updates.download(release)
                guard NSWorkspace.shared.open(url) else { throw Failure.unavailable }
            } catch { model.show(error) }
        }
    }
}

struct BackupSheet: View {
    @Environment(AppModel.self) private var model
    @State private var archive: JSON?
    @State private var report: BackupReport?
    @State private var policy = BackupConflict.fail
    @State private var importing = false

    var body: some View {
        SheetLayout(title: model.t("Portable backup", "Переносимая резервная копия")) {
            Text(model.t("The backup contains profile metadata, projects, selections and rules. Restored profiles require sign-in.",
                         "Копия содержит метаданные профилей, проекты, выбор и правила. После восстановления нужно войти."))
                .foregroundStyle(.secondary)
            HStack {
                Button(model.t("Export backup…", "Экспортировать копию…")) { export() }
                Button(model.t("Preview import…", "Предпросмотр импорта…")) { open() }
            }
            if let report {
                Divider()
                LabeledContent(model.t("Profiles", "Профили"), value: String(report.profiles))
                LabeledContent(model.t("Projects", "Проекты"), value: String(report.projects))
                LabeledContent(model.t("Conflicts", "Конфликты"), value: String(report.conflicts.count))
                LabeledContent(model.t("Validation errors", "Ошибки проверки"), value: String(report.errors.count))
                if !report.errors.isEmpty || !report.conflicts.isEmpty {
                    ScrollView {
                        Text((report.errors + report.conflicts).joined(separator: "\n"))
                            .font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                    }.frame(height: 65)
                }
                Picker(model.t("Resolve conflicts", "Разрешить конфликты"), selection: $policy) {
                    Text(model.t("Abort on conflict", "Прервать при конфликте")).tag(BackupConflict.fail)
                    Text(model.t("Keep local entries", "Сохранить локальные записи")).tag(BackupConflict.keep)
                    Text(model.t("Replace portable metadata", "Заменить переносимые метаданные")).tag(BackupConflict.replace)
                }
                Button(model.t("Apply import", "Применить импорт")) { importing = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(report.applied || !report.errors.isEmpty || (!report.conflicts.isEmpty && policy == .fail))
            }
        }
        .confirmationDialog(model.t("Apply the validated backup?", "Применить проверенную копию?"), isPresented: $importing) {
            Button(model.t("Apply", "Применить")) { preview(apply: true) }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "switchboard-backup.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.perform {
            let value = try await model.call(.backup)
            try SecureFiles.writeAtomically(Codec.encoder(pretty: true).encode(value), to: url)
            model.message = model.t("Backup saved.", "Резервная копия сохранена.")
        }
    }

    private func open() {
        let panel = NSOpenPanel()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            archive = try Codec.decoder().decode(JSON.self, from: SecureFiles.read(url))
            preview(apply: false)
        } catch { model.show(error) }
    }

    private func preview(apply: Bool) {
        guard let archive else { return }
        model.perform {
            report = try await model.call(.restore, ["archive": archive, "conflict": .string(policy.rawValue),
                                                     "dryRun": .bool(!apply)]).decoded(BackupReport.self)
            if report?.applied == true { model.message = model.t("Backup applied.", "Копия восстановлена.") }
        }
    }
}

struct DoctorSheet: View {
    @Environment(AppModel.self) private var model
    @State private var running = false
    @State private var checks: [Diagnostic] = []
    @State private var profile: UUID?
    @State private var traceStatus: TraceStatus?
    @State private var exportTrace = false

    var body: some View {
        SheetLayout(title: model.t("Diagnostics", "Диагностика"), width: 580) {
            Picker(model.t("Test API upstream", "Проверить API-провайдера"), selection: $profile) {
                Text(model.t("Skip upstream check", "Без проверки провайдера")).tag(nil as UUID?)
                ForEach(model.visibleProfiles.filter { $0.api != nil && $0.eligibleForWork }) { Text($0.name).tag(Optional($0.id)) }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(checks.indices, id: \.self) { index in
                        let check = checks[index]
                        Label(check.id, systemImage: check.state == .passed ? "checkmark.circle" :
                               check.state == .failed ? "xmark.circle" : "minus.circle")
                            .foregroundStyle(check.state == .passed ? Theme.good : check.state == .failed ? Theme.warning : .secondary)
                        Text(check.details).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 230)
            Divider()
            HStack {
                if let ends = traceStatus?.expiresAt {
                    Text(model.t("Trace ends", "Трассировка до") + " " + ends.formatted(date: .omitted, time: .shortened))
                        .font(.caption).monospacedDigit()
                    Spacer()
                    Button(model.t("Export trace…", "Экспортировать трассировку…")) { exportTrace = true }
                    Button(model.t("Discard trace", "Сбросить трассировку")) { stopTrace() }
                } else {
                    Button(model.t("Record diagnostics for 10 minutes", "Записать диагностику на 10 минут")) { startTrace() }
                        .disabled(model.demo != nil)
                }
            }
            HStack {
                if running { ProgressView().controlSize(.small) }
                Spacer()
                Button(model.t("Run checks", "Запустить проверку")) { run() }
                    .buttonStyle(.borderedProminent).disabled(running || model.demo != nil)
            }
        }
        .task {
            guard model.demo == nil else { return }
            while !Task.isCancelled {
                traceStatus = try? await model.call(.traceStatus).decoded(TraceStatus.self)
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .confirmationDialog(model.t("Export the current local trace?", "Экспортировать текущую трассировку?"), isPresented: $exportTrace) {
            Button(model.t("Choose export location…", "Выбрать место экспорта…")) { saveTrace() }
        } message: {
            Text(model.t("The trace contains event names, times and local profile IDs.", "Трассировка содержит имена событий, время и ID локальных профилей."))
        }
    }

    private func startTrace() {
        model.perform {
            traceStatus = try await model.call(.traceStart).decoded(TraceStatus.self)
        }
    }

    private func stopTrace() {
        model.perform {
            _ = try await model.call(.traceStop)
            traceStatus = nil
        }
    }

    private func saveTrace() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "switchboard-local-trace.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.perform {
            let payload = try await model.call(.traceExport, ["confirmed": .bool(true)])
            try SecureFiles.writeAtomically(Codec.encoder(pretty: true).encode(payload), to: url)
        }
    }

    private func run() {
        running = true
        model.perform {
            defer { running = false }
            let fields = profile.map { ["id": model.id($0)] } ?? [:]
            checks = try await model.call(.doctor, fields, timeout: 100).decoded([Diagnostic].self)
        }
    }
}

struct ReleaseManifest: Codable, Sendable {
    let version: String
    let artifact: URL
    let sha256: String
}

enum Updates {
    private struct Signed: Decodable { let payload: Data; let signature: Data }
    static let installedVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.1"
    private static let base = (Bundle.main.infoDictionary?["SwitchboardUpdateBase"] as? String).flatMap(URL.init(string:))
    private static let key = (Bundle.main.infoDictionary?["SwitchboardUpdateKey"] as? String).flatMap { Data(base64Encoded: $0) }
    static var isConfigured: Bool { base?.scheme == "https" && key?.count == 32 }

    static func check(channel: String) async throws -> ReleaseManifest? {
        guard isConfigured, let base, let key, ["stable", "beta"].contains(channel) else { throw Failure.unsupported }
        let url = base.appendingPathComponent(channel + ".json")
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (body, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 12))
        guard (response as? HTTPURLResponse)?.statusCode == 200, body.count <= 32768 else { throw Failure.transport }
        let record = try JSONDecoder().decode(Signed.self, from: body)
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        guard verifier.isValidSignature(record.signature, for: record.payload) else { throw Failure.integrity }
        let release = try JSONDecoder().decode(ReleaseManifest.self, from: record.payload)
        guard release.artifact.scheme == "https", release.artifact.host == base.host,
              release.artifact.user == nil, release.artifact.password == nil, release.artifact.pathExtension == "dmg",
              release.sha256.wholeMatch(of: /[a-fA-F0-9]{64}/) != nil else { throw Failure.integrity }
        return release.version.compare(installedVersion, options: [.numeric]) == .orderedDescending ? release : nil
    }

    static func download(_ release: ReleaseManifest) async throws -> URL {
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (temporary, reply) = try await session.download(for: URLRequest(url: release.artifact, timeoutInterval: 60))
        guard (reply as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.transport }
        let source = try FileHandle(forReadingFrom: temporary)
        defer { try? source.close() }
        var hash = SHA256()
        while let block = try source.read(upToCount: 1_048_576), !block.isEmpty { hash.update(data: block) }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == release.sha256.lowercased() else { throw Failure.integrity }
        let folder = try SecureFiles.directory(WorkspacePaths().root.appendingPathComponent("Downloads", isDirectory: true))
        let destination = folder.appendingPathComponent("Codex Switchboard " + UUID().uuidString + ".dmg")
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }
}
