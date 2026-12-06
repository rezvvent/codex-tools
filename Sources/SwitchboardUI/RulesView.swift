import Domain
import SwiftUI

struct RulesView: View {
    @Environment(AppModel.self) private var model
    @State private var projectID: UUID?
    @State private var target = Target.embedded
    @State private var mode = Rule.Mode.off
    @State private var priority: [UUID] = []
    @State private var origin: UUID?
    @State private var decision: RuleDecision?
    @State private var apiProfileID: UUID?
    @State private var inputModel = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                PageHeader(title: model.t("Rules", "Правила"), detail: model.t("Profile choices for new work in an allowed project.", "Выбор профиля для новой работы в разрешённом проекте.")) {
                    Button(model.t("Simulate exhaustion", "Имитировать исчерпание")) { simulate(sample: true) }
                }
                if model.workspace.projects.isEmpty {
                    BlankState(icon: "point.topleft.down.to.point.bottomright.curvepath",
                               title: model.t("Add a project to create rules", "Добавьте проект для правил"),
                               detail: model.t("Each rule applies to one launch target and project.", "Каждое правило применяется к одной цели запуска и проекту."))
                } else { editor }
                if let decision { reasons(decision) }
                modelPreview
                SwitchHistory(events: Array(model.workspace.events.prefix(10)))
            }.padding(Theme.pageInset)
        }
        .onAppear {
            projectID = model.workspace.projects.first?.id
            origin = model.visibleProfiles.first?.id
            apiProfileID = model.visibleProfiles.first { $0.api != nil }?.id
            load()
        }
        .onChange(of: projectID) { _, _ in load() }
        .onChange(of: target) { _, _ in load() }
        .accessibilityIdentifier("rules")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(title: model.t("Automatic selection", "Автоматический выбор"))
            Text(model.t("A blocked task remains in its original account. Rules can select a profile for a separate project.",
                         "Заблокированная задача остаётся в исходном аккаунте. Правило может выбрать профиль для отдельного проекта."))
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Picker(model.t("Project", "Проект"), selection: $projectID) {
                    ForEach(model.workspace.projects) { Text($0.name).tag(Optional($0.id)) }
                }.fixedSize()
                Picker(model.t("Target", "Цель"), selection: $target) {
                    Text(model.t("Built-in", "Встроенный")).tag(Target.embedded)
                    Text("CLI").tag(Target.cli)
                }.fixedSize()
                Picker(model.t("Mode", "Режим"), selection: $mode) {
                    Text(model.t("Off", "Выключено")).tag(Rule.Mode.off)
                    Text(model.t("Suggest", "Предложить")).tag(Rule.Mode.suggest)
                    Text(model.t("Select for separate work", "Выбрать для отдельной работы")).tag(Rule.Mode.separateWork)
                }.fixedSize()
            }
            Divider()
            SectionTitle(title: model.t("Allowed profiles in priority order", "Разрешённые профили по приоритету"))
            ForEach(ordered) { profile in
                HStack {
                    Toggle(profile.name, isOn: Binding(get: { priority.contains(profile.id) }, set: {
                        if $0 { priority.append(profile.id) } else { priority.removeAll { $0 == profile.id } }
                    }))
                    .toggleStyle(.checkbox)
                    Spacer()
                    if let order = priority.firstIndex(of: profile.id) {
                        Button { priority.swapAt(order, order - 1) } label: { Image(systemName: "arrow.up") }
                            .disabled(order == 0).accessibilityLabel(model.t("Raise priority", "Повысить приоритет"))
                        Button { priority.swapAt(order, order + 1) } label: { Image(systemName: "arrow.down") }
                            .disabled(order == priority.count - 1).accessibilityLabel(model.t("Lower priority", "Понизить приоритет"))
                    }
                }.font(.callout)
            }
            HStack {
                Picker(model.t("Origin for test", "Исходный профиль для теста"), selection: $origin) {
                    ForEach(model.visibleProfiles) { Text($0.name).tag(Optional($0.id)) }
                }.fixedSize()
                Button(model.t("Preview decision", "Предпросмотр решения")) { simulate(sample: false) }
                Spacer()
                Button(model.t("Save rule", "Сохранить правило")) { save() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(15)
        .panel()
    }

    private var ordered: [Profile] {
        let profiles = model.visibleProfiles.filter { $0.kind == .chatGPT }
        return priority.compactMap { id in profiles.first { $0.id == id } } + profiles.filter { !priority.contains($0.id) }
    }

    private var modelPreview: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title: model.t("Model routing", "Маршрутизация моделей"))
            if model.visibleProfiles.filter({ $0.api != nil }).isEmpty {
                Text(model.t("Add an API profile to configure allowed models and aliases.", "Добавьте профиль API, чтобы настроить модели и алиасы."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    Picker(model.t("API profile", "Профиль API"), selection: $apiProfileID) {
                        ForEach(model.visibleProfiles.filter { $0.api != nil }) { Text($0.name).tag(Optional($0.id)) }
                    }.fixedSize()
                    TextField(model.t("Requested model", "Запрошенная модель"), text: $inputModel).textFieldStyle(.roundedBorder)
                    if let apiProfileID {
                        Button(model.t("Edit model rules", "Изменить правила моделей")) { model.sheet = .modelRouting(apiProfileID) }
                    }
                }
                if let profile = model.visibleProfiles.first(where: { $0.id == apiProfileID }), let api = profile.api, !inputModel.isEmpty {
                    if let route = try? ModelRoute.resolve(inputModel, profile: api, clientModels: api.models) {
                        let reason = switch route.source {
                        case .direct: model.t("Direct", "Прямой")
                        case .alias: model.t("Alias", "Алиас")
                        case .rule(let id): api.routing?.rules.first(where: { $0.id == id })?.pattern ?? model.t("Rule", "Правило")
                        }
                        let mapping = inputModel + " → " + route.model
                        let billing = model.billing(profile.kind)
                        let display = [mapping, reason, billing, api.project ?? profile.name].joined(separator: " · ")
                        Text(display)
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(model.t("The requested model is outside the profile allowlist.", "Запрошенная модель недоступна для профиля."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(15).panel()
    }

    private func reasons(_ value: RuleDecision) -> some View {
        let demo = Demo.view(.exhausted, now: .now)
        let profiles = model.visibleProfiles + demo.profiles
        let name = profiles.first { $0.id == value.chosen }?.name
        return VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: model.t("Preview decision", "Предпросмотр решения"))
            if let name { Label(name, systemImage: "checkmark.circle").foregroundStyle(Theme.good) }
            else { Label(model.t("No eligible profile", "Нет подходящего профиля"), systemImage: "minus.circle") }
            ForEach(value.excluded.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                if let reason = value.excluded[id] {
                    Text((profiles.first { $0.id == id }?.name ?? id.uuidString) + " · " + exclusion(reason))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(15).panel()
    }

    private func exclusion(_ reason: RuleDecision.Exclusion) -> String {
        switch reason {
        case .originalProfile: model.t("Original profile", "Исходный профиль")
        case .archived: model.t("Archived", "В архиве")
        case .access: model.t("Account access", "Доступ к аккаунту")
        case .unconfirmedScope: model.t("Unconfirmed workspace", "Пространство не подтверждено")
        case .stale: model.t("Quota data is stale", "Данные квоты устарели")
        case .quota: model.t("Quota unavailable", "Квота недоступна")
        case .billing: model.t("Billing scope unavailable", "Тип биллинга недоступен")
        case .unlisted: model.t("Outside allowed list", "Вне разрешённого списка")
        case .projectBinding: model.t("Project binding takes precedence", "Привязка проекта имеет приоритет")
        case .target: model.t("Rule is off or target unavailable", "Правило выключено или цель недоступна")
        }
    }

    private func load() {
        let rule = model.workspace.settings.rules.first { $0.projectID == projectID && $0.target == target }
        mode = rule?.mode ?? .off
        priority = rule?.priority ?? []
        decision = nil
    }

    private func save() {
        guard let projectID else { return }
        var settings = model.workspace.settings
        let previous = settings.rules.first { $0.projectID == projectID && $0.target == target }
        settings.rules.removeAll { $0.projectID == projectID && $0.target == target }
        settings.rules.append(Rule(id: previous?.id ?? UUID(), mode: mode, target: target, projectID: projectID, priority: priority))
        model.save(settings)
    }

    private func simulate(sample: Bool) {
        if sample {
            decision = Demo.decision()
            return
        }
        guard let origin = model.visibleProfiles.first(where: { $0.id == origin }),
              let project = model.workspace.projects.first(where: { $0.id == projectID }) else { return }
        let rule = Rule(mode: mode, target: target, projectID: project.id, priority: priority)
        decision = RuleDecision.evaluate(rule, origin: origin, project: project, profiles: model.visibleProfiles,
                                         snapshots: model.workspace.snapshots)
    }
}

struct SwitchHistory: View {
    @Environment(AppModel.self) private var model
    let events: [SwitchEvent]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                SectionTitle(title: model.t("Profile switch history", "История переключений"))
                Spacer()
                if let relevant = events.first(where: { [.manual, .quota].contains($0.reason) && $0.previousID != nil }) {
                    Button(model.t("Restore previous", "Вернуть предыдущий")) { undo(relevant) }.controlSize(.small)
                }
            }
            if events.isEmpty { Text(model.t("No recorded switches.", "Переключений пока нет.")).font(.caption).foregroundStyle(.secondary) }
            ForEach(events) { event in
                HStack(spacing: 8) {
                    Text(event.date, format: .dateTime.hour().minute()).monospacedDigit().foregroundStyle(.secondary)
                    Text(model.targetName(event.target))
                    Text(reason(event.reason)).foregroundStyle(.secondary)
                    Spacer()
                    if let profile = model.workspace.profiles.first(where: { $0.id == event.profileID }) {
                        Text(profile.name).lineLimit(1)
                    }
                }.font(.caption)
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel()
    }

    private func reason(_ reason: SwitchEvent.Reason) -> String {
        switch reason {
        case .manual: model.t("Manual choice", "Ручной выбор")
        case .suggested: model.t("Suggested", "Предложено")
        case .quota: model.t("Separate work", "Отдельная работа")
        case .noCandidate: model.t("No eligible profile", "Нет подходящего профиля")
        case .failed: model.t("Preparation failed", "Ошибка подготовки")
        case .restored: model.t("Restored", "Восстановлено")
        case .archived: model.t("Archived", "В архиве")
        }
    }

    private func undo(_ event: SwitchEvent) {
        if model.demo != nil, let profile = model.visibleProfiles.first(where: { $0.id == event.previousID }) {
            model.selectedFor = event.target
            model.choose(profile)
            return
        }
        model.perform {
            var fields: [String: JSON] = ["target": .string(event.target.rawValue)]
            if let projectID = event.projectID { fields["project"] = model.id(projectID) }
            _ = try await model.call(.previous, fields)
        }
    }
}
