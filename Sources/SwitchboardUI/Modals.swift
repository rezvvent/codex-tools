import AppKit
import Domain
import Gateway
import ProfileService
import Storage
import SwiftUI
import SwitchboardCore
import UniformTypeIdentifiers

struct ModalBody: View {
    @Environment(AppModel.self) private var model
    let modal: Modal

    var body: some View {
        Group {
            switch modal {
            case .add: EditProfileSheet(profile: nil)
            case .edit(let id):
                if let profile = model.workspace.profiles.first(where: { $0.id == id }) { EditProfileSheet(profile: profile) }
            case .palette: ProfilePalette()
            case .login(let id):
                if let profile = model.workspace.profiles.first(where: { $0.id == id }) { LoginSheet(profile: profile) }
            case .api(let id):
                if let profile = model.workspace.profiles.first(where: { $0.id == id }) { APISheet(profile: profile) }
            case .modelRouting(let id):
                if let profile = model.workspace.profiles.first(where: { $0.id == id }) { ModelRoutingEditor(profile: profile) }
            case .workspace(let id):
                if let profile = model.workspace.profiles.first(where: { $0.id == id }) { WorkspaceSheet(profile: profile) }
            case .projectFolder(let target): ProjectFolderSheet(target: target)
            case .client: ClientSheet(existing: nil)
            case .clientEdit(let id):
                if let client = model.workspace.clients.first(where: { $0.id == id }) { ClientSheet(existing: client) }
            case .rotateKey(let id):
                if let client = model.workspace.clients.first(where: { $0.id == id }) { RotateKeySheet(client: client) }
            case .backup: BackupSheet()
            case .diagnostics: DoctorSheet()
            case .integrations: IntegrationSheet()
            case .about:
                SheetLayout(title: model.t("About Codex Switchboard", "О Codex Switchboard")) {
                    BrandMark(size: 63)
                    Text("Codex Switchboard \(Updates.installedVersion)").font(.title2.weight(.semibold))
                    Text(model.t("Native account, project and quota management for Codex on macOS.", "Менеджер профилей, проектов и квот Codex для macOS."))
                    Text(model.t("macOS 14+ · Swift 6 · arm64 and x86_64", "macOS 14+ · Swift 6 · arm64 и x86_64"))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { model.issue = nil }
    }
}

struct SheetLayout<Content: View>: View {
    @Environment(AppModel.self) private var model
    let title: String
    var width: CGFloat = 490
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { model.sheet = nil } label: { Image(systemName: "xmark.circle.fill").imageScale(.large) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(model.t("Close", "Закрыть"))
                    .keyboardShortcut(.cancelAction)
            }
            Divider()
            content
            if let error = model.issue {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(22)
        .frame(width: width)
    }
}

private struct ProjectFolderSheet: View {
    @Environment(AppModel.self) private var model
    let target: Target?
    @State private var path = ""
    @State private var browsing = false
    @State private var saving = false
    @FocusState private var focused: Bool

    var body: some View {
        SheetLayout(title: model.t("Choose a project folder", "Выберите папку проекта")) {
            HStack(spacing: 8) {
                TextField(model.t("Folder path", "Путь к папке"), text: $path)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .accessibilityIdentifier("project-folder-path")
                Button(model.t("Browse…", "Выбрать…")) { browsing = true }
            }
            HStack {
                Spacer()
                Button(model.t("Cancel", "Отмена")) { model.sheet = nil }
                Button(saving ? model.t("Saving…", "Сохранение…") :
                       target == nil ? model.t("Add project", "Добавить проект") : model.t("Open project", "Открыть проект")) {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(path.isEmpty)
                .accessibilityIdentifier("confirm-project-folder")
            }
        }
        .disabled(saving)
        .onAppear { focused = true }
        .fileImporter(isPresented: $browsing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder):
                path = folder.path
                model.issue = nil
            case .failure(let error):
                model.show(error)
            }
        }
    }

    private func save() {
        let expanded = (path as NSString).expandingTildeInPath
        var isDirectory = ObjCBool(false)
        guard let canonical = SecureFiles.canonicalPath(expanded),
              FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            model.issue = model.t("Enter the path to an existing folder.", "Укажите путь к существующей папке.")
            return
        }
        saving = true
        model.perform {
            defer { saving = false }
            let project = try await model.registerProject(URL(fileURLWithPath: canonical, isDirectory: true))
            model.sheet = nil
            model.openProject(project, target: target)
        }
    }
}

struct EditProfileSheet: View {
    @Environment(AppModel.self) private var model
    var profile: Profile?
    @State private var name = ""
    @State private var kind = ProfileKind.chatGPT
    @State private var email = ""
    @State private var group = ""
    @State private var tags = ""
    @State private var color = "indigo"
    @State private var pinned = false
    @State private var monitoring = true
    @State private var endpoint = ""
    @State private var project = ""
    @State private var models = ""
    @State private var adapter = Adapter.openAI
    @State private var saving = false
    @FocusState private var focus: Bool

    var body: some View {
        SheetLayout(title: profile == nil ? model.t("Add profile", "Добавить профиль") : model.t("Edit profile", "Редактировать профиль")) {
            Form {
                TextField(model.t("Name", "Имя"), text: $name).focused($focus).accessibilityIdentifier("profile-name")
                if profile == nil {
                    Picker(model.t("Billing", "Биллинг"), selection: $kind) {
                        ForEach(ProfileKind.allCases, id: \.self) { Text(model.billing($0)).tag($0) }
                    }
                    if kind == .chatGPT {
                        TextField(model.t("Expected email (optional)", "Ожидаемый email (необязательно)"), text: $email)
                    } else {
                        if kind == .organization {
                            TextField(model.t("Approved HTTPS base URL", "Разрешённый HTTPS base URL"), text: $endpoint)
                            Picker(model.t("Protocol", "Протокол"), selection: $adapter) {
                                Text("OpenAI").tag(Adapter.openAI)
                                Text("Anthropic").tag(Adapter.anthropic)
                                Text("Gemini").tag(Adapter.gemini)
                            }
                        }
                        TextField(model.t("Project", "Проект"), text: $project)
                        TextField(model.t("Allowed models, comma-separated", "Разрешённые модели через запятую"), text: $models)
                    }
                } else {
                    TextField(model.t("Group", "Группа"), text: $group)
                    TextField(model.t("Tags, comma-separated", "Метки через запятую"), text: $tags)
                    Picker(model.t("Color", "Цвет"), selection: $color) {
                        ForEach(["indigo", "teal", "amber", "rose", "slate"], id: \.self) { name in
                            Text(colorName(name)).tag(name)
                        }
                    }
                    Toggle(model.t("Pin profile", "Закрепить профиль"), isOn: $pinned)
                    Toggle(model.t("Monitor quota", "Отслеживать квоту"), isOn: $monitoring)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: profile == nil ? (kind == .organization ? 241 : kind == .openAI ? 174 : 143) : 247)
            HStack {
                Spacer()
                Button(model.t("Cancel", "Отмена")) { model.sheet = nil }
                Button(saving ? model.t("Saving…", "Сохранение…") : model.t("Continue", "Продолжить")) { save() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
            }
        }
        .onAppear {
            if let profile {
                name = profile.name; group = profile.group; tags = profile.tags.joined(separator: ", ")
                color = profile.color; pinned = profile.pinned; monitoring = profile.monitoring
            }
            focus = true
        }
    }

    private func colorName(_ name: String) -> String {
        switch name {
        case "teal": model.t("Teal", "Бирюзовый")
        case "amber": model.t("Amber", "Янтарный")
        case "rose": model.t("Rose", "Розовый")
        case "slate": model.t("Slate", "Серо-синий")
        default: model.t("Indigo", "Индиго")
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                if let profile {
                    let edit = ProfileEdit(name: name, color: color, group: group, tags: split(tags), pinned: pinned, monitoring: monitoring)
                    if model.demo != nil, let index = model.workspace.profiles.firstIndex(where: { $0.id == profile.id }) {
                        var changed = profile
                        changed.name = name
                        changed.color = color
                        changed.group = group
                        changed.tags = split(tags)
                        changed.pinned = pinned
                        changed.monitoring = monitoring
                        model.workspace.profiles[index] = changed
                    } else {
                        _ = try await model.call(.profileEdit, ["ids": .array([model.id(profile.id)]), "changes": JSON.encode(edit)])
                    }
                    model.sheet = nil
                } else {
                    if model.demo != nil {
                        var profile = Profile(name: name, kind: kind)
                        profile.expectedEmail = email.isEmpty ? nil : email
                        model.workspace.profiles.append(profile)
                        model.sheet = nil
                        model.section = .accounts
                        return
                    }
                    var input: [String: JSON] = ["name": .string(name), "kind": .string(kind.rawValue)]
                    if !email.isEmpty { input["email"] = .string(email) }
                    if kind != .chatGPT {
                        guard let url = URL(string: kind == .openAI ? "https://api.openai.com/v1" : endpoint) else { throw Failure.invalidInput }
                        input["api"] = try JSON.encode(APIProfile(endpoint: url, project: project.isEmpty ? nil : project,
                                                                  adapter: kind == .openAI ? .openAI : adapter, models: split(models)))
                    }
                    let profile = try await model.call(.profileAdd, input).decoded(Profile.self)
                    await model.refresh()
                    model.sheet = profile.kind == .chatGPT ? .login(profile.id) : .api(profile.id)
                }
                await model.refresh()
            } catch { model.show(error, profile: profile) }
        }
    }
}

func split(_ text: String) -> [String] {
    text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
}

struct ProfilePalette: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var text = ""
    @State private var focused = 0
    @FocusState private var inputFocus: Bool

    private var results: [Profile] {
        let terms = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.visibleProfiles.filter { profile in
            terms.isEmpty || ([profile.name, profile.workspace ?? "", profile.identity?.email ?? ""] + profile.tags)
                .contains { $0.localizedCaseInsensitiveContains(terms) }
        }
    }

    var body: some View {
        SheetLayout(title: model.t("Choose a profile", "Выберите профиль")) {
            searchField
            if results.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.visibleProfiles.isEmpty ? model.t("No profiles yet", "Профилей пока нет") :
                            model.t("No matching profiles", "Профили не найдены"))
                        .font(.callout).foregroundStyle(Theme.muted)
                    if model.visibleProfiles.isEmpty {
                        Button(model.t("Add profile", "Добавить профиль")) { model.sheet = .add }
                            .buttonStyle(WorkButtonStyle())
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, profile in
                                paletteRow(profile, selected: index == focused).id(profile.id)
                            }
                        }
                    }
                    .frame(height: 228)
                    .onChange(of: focused) { _, index in
                        if results.indices.contains(index) { reader.scrollTo(results[index].id) }
                    }
                }
            }
            HStack {
                Label(model.targetName(model.selectedFor), systemImage: model.selectedFor == .cli ? "terminal" : "macwindow")
                Spacer()
                Text(model.t("↑ ↓ Browse    ↵ Select", "↑ ↓ Просмотр    ↵ Выбор"))
            }
            .font(.caption).foregroundStyle(Theme.muted)
        }
        .onAppear { inputFocus = true }
    }

    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius)
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted).accessibilityHidden(true)
            TextField(model.t("Search by account or profile", "Поиск по аккаунту или профилю"), text: $text)
                .textFieldStyle(.plain).focused($inputFocus)
                .accessibilityIdentifier("palette-search")
                .onChange(of: results.map(\.id)) { _, _ in focused = 0 }
                .onKeyPress(.downArrow) { focused = min(focused + 1, max(0, results.count - 1)); return .handled }
                .onKeyPress(.upArrow) { focused = max(0, focused - 1); return .handled }
                .onSubmit { if results.indices.contains(focused) { choose(results[focused]) } }
        }
        .padding(.horizontal, 12).frame(minHeight: 40)
        .background(Theme.surface(scheme), in: shape)
        .overlay {
            shape.strokeBorder(inputFocus ? Theme.accent : Theme.controlBorder(scheme), lineWidth: inputFocus ? 2 : 1)
                .allowsHitTesting(false)
        }
    }

    private func paletteRow(_ profile: Profile, selected: Bool) -> some View {
        Button { choose(profile) } label: {
            HStack(spacing: 9) {
                Avatar(profile: profile, size: 31)
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.name).font(.callout.weight(.medium)).lineLimit(1)
                    Text((profile.workspace ?? profile.identity?.email ?? profile.name) + " · " + model.billing(profile.kind))
                        .font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                }
                Spacer(minLength: 4)
                ProfileStatus(profile: profile, quota: model.workspace.snapshots[profile.id])
            }
            .padding(.horizontal, 8).frame(minHeight: 43)
        }
        .buttonStyle(RowButtonStyle(selected: selected))
        .accessibilityIdentifier("palette-profile-" + profile.name)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(profile.name)
    }

    private func choose(_ profile: Profile) {
        if profile.eligibleForWork || model.demo != nil { model.choose(profile); model.sheet = nil }
        else { model.sheet = profile.kind == .chatGPT ? .login(profile.id) : .api(profile.id) }
    }
}

struct LoginSheet: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    @State private var current: LoginState?
    @State private var waiting = false

    var body: some View {
        SheetLayout(title: model.t("Sign in", "Войти") + " · " + profile.name) {
            if model.demo != nil {
                Text(model.t("This profile is part of the offline demo.", "Профиль относится к офлайн-демо."))
            } else {
                switch current?.phase {
                case .awaitingBrowser:
                    Label(model.t("Waiting for sign-in in your browser", "Ожидание входа в браузере"), systemImage: "safari")
                    if let code = current?.code {
                        Text(code).font(.system(.title2, design: .monospaced)).textSelection(.enabled)
                    }
                    if let url = current?.url {
                        Button(model.t("Open browser again", "Открыть браузер снова")) { NSWorkspace.shared.open(url) }
                    }
                    Button(model.t("Cancel sign-in", "Отменить вход")) { cancel(retry: false) }
                case .confirmIdentity, .mismatch:
                    if let identity = current?.identity {
                        LabeledContent(model.t("Account", "Аккаунт"), value: identity.email ?? identity.userID ?? "—")
                        LabeledContent(model.t("Workspace", "Пространство"), value: identity.workspace ?? model.t("Unspecified", "Не указано"))
                        LabeledContent(model.t("Plan", "Тариф"), value: identity.plan?.capitalized ?? "—")
                    }
                    if current?.phase == .mismatch {
                        Text(model.t("This login belongs to a different account or workspace.", "Вход выполнен в другой аккаунт или пространство."))
                            .foregroundStyle(Theme.warning)
                        HStack {
                            Button(model.t("Retry sign-in", "Повторить вход")) { cancel(retry: true) }
                            Button(model.t("Create separate profile", "Создать отдельный профиль")) {
                                let email = current?.identity?.email
                                model.perform(profile: profile) {
                                    _ = try await model.call(.loginCancel, ["id": model.id(profile.id)])
                                    var fields: [String: JSON] = ["name": .string((email ?? "ChatGPT").components(separatedBy: "@")[0]),
                                                                    "kind": .string(ProfileKind.chatGPT.rawValue)]
                                    if let email { fields["email"] = .string(email) }
                                    let added = try await model.call(.profileAdd, fields).decoded(Profile.self)
                                    await model.refresh()
                                    model.sheet = .login(added.id)
                                }
                            }
                        }
                    } else {
                        Button(model.t("Confirm connection", "Подтвердить подключение")) {
                            model.perform(profile: profile) {
                                _ = try await model.call(.loginConfirm, ["id": model.id(profile.id)], timeout: 60)
                                model.sheet = nil
                                model.message = model.t("Connected. The initial quota was requested.", "Профиль подключён. Первый снимок квоты запрошен.")
                            }
                        }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    }
                default:
                    if let problem = current?.problem { Text(model.failure(problem)).foregroundStyle(Theme.warning) }
                    Text(model.t("Codex opens the official ChatGPT sign-in in your browser. Review the selected account here after sign-in.",
                                 "Codex откроет официальный вход ChatGPT в браузере. После входа проверьте выбранный аккаунт здесь."))
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(model.t("Sign in with ChatGPT", "Войти через ChatGPT")) { begin(device: false) }
                            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        Button(model.t("Device code", "Код устройства")) { begin(device: true) }
                    }
                    .disabled(waiting)
                    if waiting { ProgressView().controlSize(.small) }
                    Link(model.t("Commercial integration requirements", "Требования коммерческой интеграции"),
                         destination: URL(string: "https://learn.chatgpt.com/docs/sign-in-with-chatgpt")!)
                }
            }
        }
        .task {
            guard model.demo == nil else { return }
            while !Task.isCancelled {
                if let value = try? await model.call(.loginStatus, ["id": model.id(profile.id)], timeout: 5),
                   let next = try? value.decoded(LoginState?.self) { current = next }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    private func begin(device: Bool) {
        waiting = true
        model.issue = nil
        Task {
            defer { waiting = false }
            do {
                let state = try await model.call(.login, ["id": model.id(profile.id), "device": .bool(device)]).decoded(LoginState.self)
                current = state
                if let url = state.url { NSWorkspace.shared.open(url) }
            } catch { model.show(error, profile: profile) }
        }
    }

    private func cancel(retry: Bool) {
        model.perform(profile: profile) {
            _ = try await model.call(.loginCancel, ["id": model.id(profile.id)])
            current = nil
            if retry { begin(device: false) } else { model.sheet = nil }
        }
    }
}

struct WorkspaceSheet: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    @State private var choices: [WorkspaceOption] = []
    @State private var selection: String?
    @State private var loading = true
    @State private var prompt = false

    var body: some View {
        SheetLayout(title: model.t("Choose workspace", "Выбрать пространство")) {
            let jobs = model.workspace.jobs.filter { $0.profileID == profile.id && $0.phase.holdsProject }
            Text(model.t("Codex stops loaded chats when changing a workspace. Completed chats stay bound to their original workspace.",
                         "При смене пространства Codex останавливает загруженные чаты. Завершённые чаты сохраняют исходную привязку."))
                .foregroundStyle(.secondary)
            if !jobs.isEmpty {
                ForEach(jobs) { job in
                    Button(model.t("Review active chat ", "Открыть активный чат ") + String(job.id.uuidString.prefix(8))) {
                        model.jobID = job.id
                        model.projectID = job.projectID
                        model.section = .projects
                        model.sheet = nil
                    }
                }
            }
            if loading { ProgressView() }
            List(choices, selection: $selection) { choice in
                HStack { Text(choice.name); Spacer(); if choice.current { Image(systemName: "checkmark") } }
                    .tag(choice.accountID)
            }.frame(height: 125)
            Button(model.t("Switch workspace…", "Переключить пространство…")) { prompt = true }
                .disabled(selection == nil || !jobs.isEmpty || choices.first(where: { $0.accountID == selection })?.current == true)
                .buttonStyle(.borderedProminent)
        }
        .confirmationDialog(model.t("Switch to the selected workspace?", "Переключить рабочее пространство?"),
                            isPresented: $prompt, titleVisibility: .visible) {
            Button(model.t("Switch and allow SSO", "Переключить с разрешением SSO")) { change() }
        }
        .task {
            defer { loading = false }
            do { choices = try await model.call(.workspaces, ["id": model.id(profile.id)]).decoded([WorkspaceOption].self) }
            catch { model.show(error, profile: profile) }
        }
    }

    private func change() {
        guard let selection else { return }
        model.perform(profile: profile) {
            let data = try await model.call(.switchWorkspace, ["id": model.id(profile.id), "account": .string(selection), "browser": .bool(true)], timeout: 55)
            if let state = try data.decoded(LoginState?.self), let url = state.url {
                NSWorkspace.shared.open(url)
                model.sheet = .login(profile.id)
            } else {
                model.sheet = nil
                model.message = model.t("Workspace verified.", "Рабочее пространство подтверждено.")
            }
        }
    }
}

struct APISheet: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    @State private var key = ""
    @State private var models = ""
    @State private var aliases = ""
    @State private var saving = false

    var body: some View {
        SheetLayout(title: model.t("API project", "Проект API") + " · " + profile.name) {
            if let api = profile.api {
                LabeledContent(model.t("Endpoint", "Адрес"), value: api.endpoint.absoluteString)
                LabeledContent(model.t("Project", "Проект"), value: api.project ?? model.t("Key’s project", "Проект ключа"))
            }
            SecureField(model.t("Project API key", "Ключ проекта API"), text: $key)
                .textFieldStyle(.roundedBorder)
            TextField(model.t("Allowed models", "Разрешённые модели"), text: $models).textFieldStyle(.roundedBorder)
            TextField(model.t("Aliases (alias=model, …)", "Алиасы (alias=model, …)"), text: $aliases).textFieldStyle(.roundedBorder)
            HStack {
                Text(model.t("A connection check reads the published model catalog.", "Проверка соединения читает каталог моделей."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(saving ? model.t("Checking…", "Проверка…") : model.t("Save", "Сохранить")) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || (profile.authorization != .connected && key.isEmpty))
            }
        }
        .onAppear {
            models = profile.api?.models.joined(separator: ", ") ?? ""
            aliases = profile.api?.aliases.sorted(by: { $0.key < $1.key }).map { $0.key + "=" + $0.value }.joined(separator: ", ") ?? ""
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false; key = "" }
            do {
                var mapped: [String: String] = [:]
                for line in split(aliases) {
                    let parts = line.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
                    guard parts.count == 2, mapped[parts[0]] == nil else { throw Failure.invalidInput }
                    mapped[parts[0]] = parts[1]
                }
                let id = model.id(profile.id)
                _ = try await model.call(.apiModels, ["id": id, "models": JSON.encode(split(models)), "aliases": JSON.encode(mapped)])
                if !key.isEmpty {
                    _ = try await model.call(.apiConnect, ["id": id, "key": .string(key)], timeout: 60)
                }
                await model.refresh()
                model.sheet = nil
            } catch { model.show(error, profile: profile) }
        }
    }
}
