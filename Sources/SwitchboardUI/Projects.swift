import AppKit
import CodexRuntime
import Domain
import SessionCoordinator
import SwiftUI

struct Projects: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var pickedModel = ""
    @State private var availableModels: [String] = []
    @State private var threads: [ChatSummary] = []
    @State private var sending = false
    @State private var review = false
    @State private var previousChoice: UUID?
    @State private var inspectingHistory = false
    @State private var diff = ""
    @State private var showDiff = false
    @State private var demoAnswer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: model.t("Projects", "Проекты"), detail: model.t("Working folders, chat history and launch targets.", "Рабочие папки, история чатов и цели запуска.")) {
                Button { model.addProject() } label: { Label(model.t("Add project", "Добавить проект"), systemImage: "folder.badge.plus") }
                    .buttonStyle(WorkButtonStyle(kind: model.workspace.projects.isEmpty ? .primary : .secondary))
                    .accessibilityIdentifier("add-project")
            }
            if model.workspace.projects.isEmpty {
                BlankState(icon: "folder", title: model.t("No projects yet", "Проектов пока нет"),
                           detail: model.t("Choose a working folder to open or resume a Codex session.", "Выберите папку для запуска или продолжения сессии Codex."))
                Spacer()
            } else {
                HStack(alignment: .top, spacing: Theme.spacing) {
                    projectList.frame(minWidth: 140, idealWidth: 178, maxWidth: 215)
                    if let project {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                projectHeader(project)
                                chatPanel(project)
                                history(project)
                            }
                            .padding(1)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(Theme.pageInset)
        .onAppear { if model.projectID == nil { model.projectID = model.workspace.projects.first?.id } }
        .onChange(of: model.projectID) { _, _ in
            threads = []; pickedModel = ""; availableModels = []; demoAnswer = ""; previousChoice = nil
            inspectingHistory = false
        }
        .task(id: model.jobID) { await pollChat() }
        .sheet(isPresented: $showDiff) {
            SheetLayout(title: model.t("Project changes", "Изменения проекта"), width: 620) {
                ScrollView {
                    Text(diff.isEmpty ? model.t("No tracked diff returned by Git.", "Git не показал изменений отслеживаемых файлов.") : diff)
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 300)
            }.environment(model)
        }
        .confirmationDialog(model.t("Mark this chat as reviewed?", "Отметить чат проверенным?"), isPresented: $review) {
            if let job = model.chat?.job {
                Button(model.t("I’ve reviewed the chat and changes", "История и изменения проверены")) {
                    model.perform {
                        _ = try await model.call(.chatReview, ["id": model.id(job.id)])
                        model.chat = try await model.call(.chatState, ["id": model.id(job.id)]).decoded(ChatState.self)
                    }
                }
            }
        } message: {
            Text(model.t("A new turn starts only when you send it.", "Новый ход начнётся после ручной отправки."))
        }
        .accessibilityIdentifier("projects")
    }

    private var project: Project? {
        model.workspace.projects.first { $0.id == model.projectID } ?? model.workspace.projects.first
    }

    private var projectList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                SectionTitle(title: model.t("Folders", "Папки"))
                    .padding(.leading, 7).padding(.bottom, 5)
                ForEach(model.workspace.projects.sorted(by: {
                    if $0.pinned != $1.pinned { return $0.pinned }
                    return ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast)
                })) { project in
                    Button { model.setProject(project) } label: {
                        HStack(spacing: 7) {
                            Image(systemName: project.pinned ? "pin.fill" : "folder")
                                .foregroundStyle(Theme.muted).frame(width: 16).accessibilityHidden(true)
                            Text(project.name).font(.callout.weight(.medium)).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).frame(minHeight: 34)
                    }
                    .buttonStyle(RowButtonStyle(selected: model.projectID == project.id))
                    .accessibilityAddTraits(model.projectID == project.id ? [.isSelected] : [])
                    .help(project.name)
                }
            }.padding(10)
        }
        .panel()
    }

    private func projectHeader(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(project.name).font(.title2.weight(.semibold))
                Spacer()
                Button {
                    var changed = project
                    changed.pinned.toggle()
                    update(changed)
                } label: { Image(systemName: project.pinned ? "pin.fill" : "pin") }
                    .help(model.t("Pin project", "Закрепить проект"))
                Menu(model.t("Open in…", "Открыть в…")) {
                    Button("Codex CLI") { model.launchCLI(project) }.disabled(model.demo != nil || model.openingClient)
                    Button("Visual Studio Code") { openIDE(project) }.disabled(model.demo != nil)
                    Button("Codex macOS") { openDesktop() }.disabled(model.demo != nil)
                    Divider()
                    Button(model.t("New Git worktree…", "Новый Git worktree…")) { newWorktree(project) }.disabled(model.demo != nil)
                }.fixedSize()
            }
            Text(project.path).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            LabeledContent(model.t("New chat profile", "Профиль нового чата"),
                           value: model.selection(.embedded, project: project).map { $0.name + " · " + ($0.workspace ?? model.billing($0.kind)) }
                            ?? model.t("Choose a profile first", "Сначала выберите профиль"))
                .font(.caption)
            LabeledContent(model.t("CLI profile", "Профиль CLI"), value: model.selection(.cli, project: project)?.name ?? "—").font(.caption)
            Picker(model.t("Project binding", "Привязка проекта"), selection: Binding(
                get: { project.profileID }, set: { id in
                    var updated = project
                    updated.profileID = id
                    if updated.backupProfileID == id { updated.backupProfileID = nil }
                    update(updated)
                }
            )) {
                Text(model.t("Follow target default", "Профиль цели по умолчанию")).tag(nil as UUID?)
                ForEach(model.visibleProfiles.filter { $0.kind != .organization }) { profile in Text(profile.name).tag(Optional(profile.id)) }
            }
            if model.demo == nil { backupProfilePicker(project) }
            Toggle(model.t("Allow simultaneous sessions in this folder", "Разрешить параллельные сессии в папке"),
                   isOn: Binding(get: { project.sharedAccess }, set: { value in var updated = project; updated.sharedAccess = value; update(updated) }))
                .font(.caption)
        }
        .padding(13).panel()
    }

    private func backupProfilePicker(_ project: Project) -> some View {
        Picker(model.t("Automatic continuation on quota", "Автопродолжение при лимите"), selection: Binding(
            get: { project.backupProfileID }, set: { id in
                var updated = project
                updated.backupProfileID = id
                update(updated)
            }
        )) {
            Text(model.t("Off", "Выключено")).tag(nil as UUID?)
            ForEach(model.visibleProfiles.filter { $0.kind != .organization && $0.id != project.profileID }) { profile in
                Text(profile.name).tag(Optional(profile.id))
            }
        }
        .help(model.t("Use this account when a built-in chat or a Codex CLI session started through Switchboard reaches its quota.",
                      "Этот аккаунт продолжит задачу при исчерпании квоты во встроенном чате или в Codex CLI, запущенном через Switchboard."))
        .accessibilityIdentifier("automatic-backup-profile")
    }

    private func chatPanel(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                SectionTitle(title: model.t("Built-in Codex", "Встроенный Codex"))
                Spacer()
                if let chat = model.chat {
                    StatusMark(title: phase(chat.job.phase), symbol: "circle.dotted", tone: .secondary)
                }
                if model.jobID != nil {
                    Button(model.t("New chat", "Новый чат")) {
                        model.jobID = nil
                        model.chat = nil
                        demoAnswer = ""
                        previousChoice = nil
                        inspectingHistory = false
                    }
                }
            }
            if let chat = model.chat {
                let profile = model.workspace.profiles.first { $0.id == chat.job.profileID }
                Text([profile?.name, profile?.workspace, chat.job.model, chat.approvalPolicy, chat.sandbox].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if chat.job.phase == .needsReview || chat.job.phase == .blockedByQuota {
                    HStack {
                        Button(model.t("Read chat history", "Просмотреть историю")) { read(chat.job.id) }.disabled(chat.job.threadID == nil)
                        if chat.job.phase == .needsReview {
                            Button(model.t("View Git diff", "Показать Git diff")) { readDiff(project) }
                            Button(model.t("Mark reviewed…", "Отметить проверенным…")) { review = true }
                                .disabled(chat.job.reconciledAt == nil)
                        }
                    }.controlSize(.small)
                }
                ForEach(chat.approvals) { request in approvals(request) }
            }
            if model.demo == nil { continuationControls(project) }
            if let text = model.chat?.text.nilIfEmpty ?? demoAnswer.nilIfEmpty {
                ScrollView {
                    Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 55, idealHeight: 140, maxHeight: 210)
            }
            if model.chat?.job.phase.holdsProject == true, let job = model.chat?.job {
                Button { model.perform { _ = try await model.call(.chatInterrupt, ["id": model.id(job.id)]) } } label: {
                    Label(model.t("Interrupt", "Прервать"), systemImage: "stop.circle")
                }.disabled(job.turnID == nil)
            } else {
                TextEditor(text: $draft)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(height: 62)
                    .padding(4)
                    .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityLabel(model.t("Prompt", "Запрос"))
                    .accessibilityIdentifier("chat-input")
                HStack {
                    if model.demo == nil {
                        if availableModels.isEmpty {
                            Button(model.t("Load models", "Загрузить модели")) { loadModels(project) }
                        } else {
                            Picker(model.t("Model", "Модель"), selection: $pickedModel) {
                                Text(model.t("Provider default", "По умолчанию у провайдера")).tag("")
                                ForEach(availableModels, id: \.self) { Text($0).tag($0) }
                            }.fixedSize()
                        }
                    }
                    Spacer()
                    Button(sending ? model.t("Starting…", "Запуск…") : model.jobID == nil ? model.t("Send", "Отправить") : model.t("Continue here", "Продолжить здесь")) {
                        send(project)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending ||
                              model.chat?.job.phase == .blockedByQuota || model.chat?.job.phase == .needsReview)
                }
            }
        }.padding(13).panel()
    }

    @ViewBuilder private func continuationControls(_ project: Project) -> some View {
        if let next = model.chat?.continuationID {
            Button(model.t("Open continued chat", "Открыть продолжение")) { selectJob(next) }
                .disabled(sending)
        } else if let source = model.chat?.job ?? latestJob(in: project), source.canContinueOnAnotherProfile {
            if let automatic = source.automaticContinuation, automatic.failure == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.t("Continuing automatically…", "Автоматическое продолжение…"))
                }
                .accessibilityIdentifier("automatic-continuation")
            } else {
                if let failure = source.automaticContinuation?.failure {
                    Text(model.t("Automatic continuation stopped", "Автопродолжение остановлено") + " · " + model.failure(failure))
                        .font(.caption).foregroundStyle(Theme.warning)
                }
                let candidates = model.visibleProfiles.filter {
                    $0.id != source.profileID && $0.eligibleForWork && $0.kind != .organization &&
                        (project.profileID == nil || project.profileID == $0.id || project.backupProfileID == $0.id)
                }
                HStack {
                    if model.chat == nil {
                        if let profile = model.workspace.profiles.first(where: { $0.id == source.profileID }) {
                            Text(profile.name).lineLimit(1)
                        }
                        Text(phase(source.phase)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                    }
                    Menu(model.t("Continue on another account", "Продолжить на другом аккаунте")) {
                        ForEach(candidates) { profile in
                            Button([profile.name, profile.workspace].compactMap { $0 }.joined(separator: " · ")) {
                                continueTask(source, on: profile)
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(candidates.isEmpty || sending)
                    .help(model.t("Choose a connected account allowed by the project binding.",
                                  "Выберите подключённый аккаунт, доступный по привязке проекта."))
                    .accessibilityIdentifier("continue-on-another-account")
                }.controlSize(.small)
            }
        }
    }

    private func latestJob(in project: Project) -> Job? {
        guard model.jobID == nil else { return nil }
        return model.workspace.jobs.first { $0.projectID == project.id }
    }

    private func continueTask(_ job: Job, on profile: Profile) {
        guard !sending else { return }
        let selected = model.jobID
        sending = true
        model.perform(profile: profile) {
            defer { sending = false }
            let state = try await model.call(.chatContinue, ["id": model.id(job.id), "profile": model.id(profile.id)],
                                             timeout: 120).decoded(ChatState.self)
            guard project?.id == job.projectID, model.jobID == selected else { return }
            model.chat = state
            model.jobID = state.job.id
            previousChoice = state.job.id
            inspectingHistory = false
            pickedModel = ""
            draft = ""
        }
    }

    private func selectJob(_ id: UUID) {
        inspectingHistory = true
        previousChoice = id
        model.jobID = id
        model.chat = nil
        read(id)
    }

    private func history(_ project: Project) -> some View {
        let jobs = model.workspace.jobs.filter { $0.projectID == project.id }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(title: model.t("Chats and jobs", "Чаты и задачи"))
                Spacer()
                Button(model.t("Refresh chat list", "Обновить список чатов")) { loadThreads(project) }
                    .disabled(model.demo != nil)
            }
            if jobs.isEmpty {
                Text(model.t("Job history is empty.", "История задач пуста.")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(jobs.prefix(12))) { job in
                Button { selectJob(job.id) } label: {
                    HStack {
                        Text(threads.first { $0.id == job.threadID }?.title ?? model.workspace.profiles.first { $0.id == job.profileID }?.name ?? "Codex")
                            .lineLimit(1)
                        Spacer()
                        Text(phase(job.phase)).foregroundStyle(.secondary)
                        Text(job.updatedAt, style: .relative).monospacedDigit().foregroundStyle(.secondary)
                    }.padding(.vertical, 3).contentShape(Rectangle())
                }.buttonStyle(.plain).font(.caption)
            }
        }.padding(13).panel()
    }

    private func approvals(_ approval: Approval) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(model.t("Codex requests approval", "Codex запрашивает разрешение"), systemImage: "lock.shield")
                .font(.caption.weight(.semibold))
            Text(approval.detail).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            HStack {
                Button(model.t("Decline", "Отклонить")) { answer(approval, accept: false) }
                if approval.kind != "item/permissions/requestApproval" {
                    Button(model.t("Approve once", "Разрешить один раз")) { answer(approval, accept: true) }
                }
            }.controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
    }

    private func phase(_ phase: JobPhase) -> String {
        switch phase {
        case .queued: model.t("Queued", "В очереди")
        case .starting: model.t("Starting", "Запускается")
        case .running: model.t("Running", "Выполняется")
        case .blockedByQuota: model.t("Blocked by quota", "Заблокировано квотой")
        case .interrupted: model.t("Interrupted", "Прервано")
        case .needsReview: model.t("Review required", "Нужна проверка")
        case .completed: model.t("Completed", "Завершено")
        case .failed: model.t("Failed", "Ошибка")
        case .cancelled: model.t("Cancelled", "Отменено")
        }
    }

    private func pollChat() async {
        guard model.demo == nil, let id = model.jobID else { return }
        while !Task.isCancelled {
            do {
                let state = try await model.call(.chatState, ["id": model.id(id)], timeout: 5).decoded(ChatState.self)
                guard model.jobID == id else { return }
                if !inspectingHistory, state.job.automaticContinuation != nil, let next = state.continuationID {
                    let continued = try await model.call(.chatState, ["id": model.id(next)], timeout: 5).decoded(ChatState.self)
                    guard model.jobID == id, !inspectingHistory else { return }
                    model.chat = continued
                    model.jobID = next
                    previousChoice = next
                    pickedModel = ""
                    return
                }
                model.chat = state
                let automaticPending = state.job.automaticContinuation.map { $0.failure == nil } == true && state.continuationID == nil
                if !state.job.phase.holdsProject && !automaticPending { await model.refresh(); return }
                try await Task.sleep(for: .milliseconds(350))
            } catch { if !Task.isCancelled { model.show(error) }; return }
        }
    }

    private func send(_ project: Project) {
        if model.demo != nil {
            demoAnswer = model.t("Demo response · The selected profile is ready for a new session in ", "Ответ демо · Выбранный профиль готов к новой сессии в ") + project.name + "."
            draft = ""
            return
        }
        sending = true
        let text = draft
        model.perform {
            defer { sending = false }
            var fields: [String: JSON] = ["project": model.id(project.id), "text": .string(text)]
            if let job = previousChoice ?? model.jobID { fields["job"] = model.id(job) }
            if !pickedModel.isEmpty { fields["model"] = .string(pickedModel) }
            let state = try await model.call(.chatStart, fields, timeout: 95).decoded(ChatState.self)
            model.chat = state
            model.jobID = state.job.id
            previousChoice = state.job.id
            inspectingHistory = false
            draft = ""
        }
    }

    private func read(_ id: UUID) {
        model.perform {
            let initial = try await model.call(.chatState, ["id": model.id(id)]).decoded(ChatState.self)
            guard model.jobID == id else { return }
            model.chat = initial
            if !initial.job.phase.holdsProject, initial.job.threadID != nil {
                let inspected = try await model.call(.chatInspect, ["id": model.id(id)]).decoded(ChatState.self)
                if model.jobID == id { model.chat = inspected }
            }
        }
    }

    private func readDiff(_ project: Project) {
        model.perform {
            diff = try await Command.capture("/usr/bin/git", ["diff", "--no-ext-diff", "HEAD", "--"], cwd: URL(fileURLWithPath: project.path))
            showDiff = true
        }
    }

    private func answer(_ approval: Approval, accept: Bool) {
        model.perform { _ = try await model.call(.approve, ["id": model.id(approval.id), "accept": .bool(accept)]) }
    }

    private func update(_ project: Project) {
        if model.demo != nil, let index = model.workspace.projects.firstIndex(where: { $0.id == project.id }) {
            model.workspace.projects[index] = project
        } else {
            model.perform { _ = try await model.call(.project, payload: JSON.encode(project)) }
        }
    }

    private func loadThreads(_ project: Project) {
        model.perform { threads = try await model.call(.threads, ["id": model.id(project.id)]).decoded([ChatSummary].self) }
    }

    private func loadModels(_ project: Project) {
        guard let profile = model.selection(.embedded, project: project) else { model.show(Failure.authentication); return }
        model.perform(profile: profile) {
            availableModels = try await model.call(.models, ["id": model.id(profile.id)]).decoded([String].self)
        }
    }

    private func newWorktree(_ project: Project) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = project.name + "-worktree"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.perform {
            let value = try await model.call(.worktree, ["id": model.id(project.id), "path": .string(url.path)], timeout: 70).decoded(Project.self)
            model.setProject(value)
        }
    }

    private func openIDE(_ project: Project) {
        let options = ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92"]
        guard let url = options.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first else {
            model.show(Failure.notFound); return
        }
        let config = NSWorkspace.OpenConfiguration()
        let folder = URL(fileURLWithPath: project.path, isDirectory: true)
        NSWorkspace.shared.open([folder], withApplicationAt: url, configuration: config) { _, _ in }
        model.message = model.t("Use the Codex extension’s account picker to confirm the workspace.", "Проверьте рабочее пространство через выбор аккаунта в расширении Codex.")
    }

    private func openDesktop() {
        let options = ["com.openai.codex", "com.openai.chat"]
        guard let app = options.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first else {
            model.show(Failure.notFound); return
        }
        NSWorkspace.shared.openApplication(at: app, configuration: .init()) { _, _ in }
        model.message = model.t("Confirm your account and workspace in the official app.", "Подтвердите аккаунт и рабочее пространство в официальном приложении.")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
