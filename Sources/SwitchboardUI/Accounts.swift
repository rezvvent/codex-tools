import Domain
import ProfileService
import SwiftUI

struct ProfileCard: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    var focused = false
    var showsIdentity = true

    private var snapshot: QuotaSnapshot? { model.workspace.snapshots[profile.id] }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 10) {
                if showsIdentity {
                    HStack(spacing: 9) {
                        Avatar(profile: profile, size: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name).font(.system(.callout, weight: .semibold)).lineLimit(1).help(profile.name)
                            Text(profile.workspace ?? model.billing(profile.kind))
                                .font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if model.active?.id == profile.id {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                                .accessibilityLabel(model.t("Default profile", "Профиль по умолчанию"))
                        } else if profile.pinned {
                            Image(systemName: "pin").foregroundStyle(Theme.muted).font(.caption)
                                .accessibilityLabel(model.t("Pinned", "Закреплён"))
                        }
                    }
                }
                ProfileStatus(profile: profile, quota: snapshot, now: context.date)
                if let snapshot, !snapshot.pools.isEmpty {
                    ForEach(snapshot.pools) { pool in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(pool.name).font(.caption.weight(.semibold)).lineLimit(1)
                            ForEach(pool.windows) { window in
                                Meter(window: window, now: context.date)
                            }
                            if pool.windows.isEmpty {
                                Text(model.t("No quota windows reported", "Окна квоты отсутствуют")).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    snapshotLabel(snapshot)
                } else {
                    Text(profile.kind == .chatGPT ? model.t("No quota snapshot", "Снимка квоты пока нет") : model.t("API project billing", "Биллинг проекта API"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = profile.problem {
                    Text(model.failure(error)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.spacing)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .panel(emphasized: focused)
        }
    }

    private func snapshotLabel(_ snapshot: QuotaSnapshot) -> some View {
        HStack(spacing: 6) {
            Image(systemName: snapshot.confirmed ? "checkmark.shield" : "clock")
            Text(snapshot.source == .demonstration ? model.t("Sample data", "Тестовые данные") :
                    snapshot.confirmed ? model.t("Provider confirmed", "Подтверждено провайдером") :
                    model.t("Observed estimate", "Наблюдаемая оценка"))
            Spacer()
            Text(snapshot.capturedAt, style: .relative).monospacedDigit()
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}

struct Accounts: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var search = ""
    @State private var filter = "current"
    @State private var sort = "name"
    @State private var selected = Set<UUID>()
    @State private var tagText = ""
    @State private var tagDialog = false
    @AppStorage("switchboard-accounts-table") private var table = true

    var body: some View {
        let matches = filtered
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: model.t("Accounts", "Аккаунты"), detail: model.t("Profiles, billing scopes and quota windows.", "Профили, биллинг и окна квот.")) {
                Button { model.sheet = .add } label: { Label(model.t("Add profile", "Добавить профиль"), systemImage: "plus") }
                    .buttonStyle(WorkButtonStyle(kind: .primary))
            }
            filterBar(count: matches.count)
            if !selected.isEmpty { batchBar }
            if matches.isEmpty {
                BlankState(icon: "person.crop.rectangle.stack", title: model.t("No profiles found", "Профили не найдены"),
                           detail: search.isEmpty ? model.t("Add a profile or change the filter.", "Добавьте профиль или измените фильтр.") :
                            model.t("Search by name, account, workspace or tag.", "Ищите по имени, аккаунту, пространству или метке."))
                Spacer()
            } else if table {
                accountTable(matches)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 11, alignment: .top)], alignment: .leading, spacing: 11) {
                        ForEach(matches) { profile in
                            VStack(spacing: 7) {
                                ProfileCard(profile: profile, focused: selected.contains(profile.id))
                                HStack {
                                    Toggle(isOn: Binding(get: { selected.contains(profile.id) }, set: { checked in
                                        if checked { selected.insert(profile.id) } else { selected.remove(profile.id) }
                                    })) { Text(model.t("Select", "Выбрать")) }
                                    .toggleStyle(.checkbox)
                                    .accessibilityLabel(model.t("Select ", "Выбрать ") + profile.name)
                                    Spacer()
                                    Button(model.t("Details", "Подробности")) { model.showAccount(profile.id) }
                                    Button { model.choose(profile) } label: {
                                        Image(systemName: "arrow.turn.down.right").accessibilityLabel(model.t("Use profile", "Использовать профиль"))
                                    }.disabled(model.demo == nil && !profile.eligibleForWork)
                                }
                                .font(.caption)
                            }
                        }
                    }
                    .padding(1)
                }
            }
        }
        .padding(Theme.pageInset)
        .inspector(isPresented: Binding(get: { model.inspectedProfileID != nil }, set: { if !$0 { model.inspectedProfileID = nil } })) {
            if let id = model.inspectedProfileID, let profile = model.workspace.profiles.first(where: { $0.id == id }) {
                AccountInspector(profile: profile).environment(model)
                    .inspectorColumnWidth(min: 242, ideal: 286, max: 360)
            }
        }
        .onChange(of: model.workspace.profiles.map(\.id)) { _, ids in
            if let current = model.inspectedProfileID, !ids.contains(current) { model.inspectedProfileID = nil }
        }
        .alert(model.t("Set tags for selected accounts", "Назначить метки профилям"), isPresented: $tagDialog) {
            TextField(model.t("Comma-separated tags", "Метки через запятую"), text: $tagText)
            Button(model.t("Cancel", "Отмена"), role: .cancel) {}
            Button(model.t("Save", "Сохранить")) {
                edit(ProfileEdit(tags: tagText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }))
            }
        }
        .accessibilityIdentifier("accounts")
    }

    private var filtered: [Profile] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = model.workspace.profiles.filter { profile in
            if (filter == "archived") != profile.archived { return false }
            if filter == "signIn", profile.authorization == .connected { return false }
            if filter == "issues", !model.needsAttention(profile) { return false }
            if term.isEmpty { return true }
            return ([profile.name, profile.identity?.email ?? "", profile.workspace ?? "", profile.group] + profile.tags)
                .contains { $0.localizedCaseInsensitiveContains(term) }
        }
        return values.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            if sort == "usage" {
                let first = model.workspace.snapshots[a.id]?.windows.map(\.visibleUsed).max() ?? -1
                let second = model.workspace.snapshots[b.id]?.windows.map(\.visibleUsed).max() ?? -1
                if first != second { return first > second }
            }
            if sort == "group", a.group != b.group { return a.group.localizedStandardCompare(b.group) == .orderedAscending }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func filterBar(count: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { searchField; filterControls; resultCount(count) }
            VStack(alignment: .leading, spacing: 8) {
                searchField
                HStack { filterControls; Spacer(minLength: 0); resultCount(count) }
            }
        }
    }

    private func resultCount(_ count: Int) -> some View {
        Text(model.t("Profiles", "Профили") + " · " + count.formatted())
            .font(.caption).foregroundStyle(Theme.muted).monospacedDigit().fixedSize()
    }

    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius)
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted).accessibilityHidden(true)
            TextField(model.t("Search profiles", "Поиск профилей"), text: $search)
                .textFieldStyle(.plain).focused($searchFocused)
                .accessibilityIdentifier("account-search")
            if !search.isEmpty {
                Button { search = ""; searchFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted)
                    .accessibilityLabel(model.t("Clear search", "Очистить поиск"))
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(minWidth: 158, minHeight: Theme.controlHeight)
        .background(Theme.surface(scheme), in: shape)
        .overlay {
            shape.strokeBorder(searchFocused ? Theme.accent : Theme.controlBorder(scheme), lineWidth: searchFocused ? 2 : 1)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var filterControls: some View {
        filterMenu(model.t("Filter", "Фильтр"), selection: $filter, choices: [
            ("current", model.t("Current", "Текущие")), ("issues", model.t("Need attention", "Требуют внимания")),
            ("signIn", model.t("Needs sign-in", "Требуется вход")), ("archived", model.t("Archived", "Архив"))
        ])
        filterMenu(model.t("Sort by", "Сортировка"), selection: $sort, choices: [
            ("name", model.t("Name", "Имя")), ("usage", model.t("Quota used", "Использовано")), ("group", model.t("Group", "Группа"))
        ])
        Picker(model.t("Layout", "Вид"), selection: $table) {
            Image(systemName: "square.grid.2x2").accessibilityLabel(model.t("Cards", "Карточки")).tag(false)
            Image(systemName: "tablecells").accessibilityLabel(model.t("Table", "Таблица")).tag(true)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
    }

    private func filterMenu(_ title: String, selection: Binding<String>, choices: [(String, String)]) -> some View {
        let current = choices.first { $0.0 == selection.wrappedValue }?.1 ?? title
        return Menu {
            Picker(title, selection: selection) {
                ForEach(choices, id: \.0) { item in Text(item.1).tag(item.0) }
            }
        } label: {
            HStack(spacing: 7) {
                Text(current)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
            }
            .font(.callout.weight(.medium)).foregroundStyle(Theme.foreground)
            .padding(.horizontal, 10).frame(minHeight: Theme.controlHeight)
            .background(Theme.surface(scheme), in: RoundedRectangle(cornerRadius: Theme.controlRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Theme.controlBorder(scheme), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(title).accessibilityValue(current)
    }

    private var batchBar: some View {
        HStack {
            Text("\(selected.count) " + model.t("selected", "выбрано")).font(.caption.weight(.medium))
            Button(model.t("Refresh", "Обновить")) { model.refreshQuotas(selected) }
            Button(model.t("Tags", "Метки")) { tagDialog = true }
            Menu(model.t("Monitoring", "Мониторинг")) {
                Button(model.t("Enable", "Включить")) { edit(ProfileEdit(monitoring: true)) }
                Button(model.t("Disable", "Выключить")) { edit(ProfileEdit(monitoring: false)) }
            }.fixedSize()
            Button(filter == "archived" ? model.t("Restore", "Восстановить") : model.t("Archive", "В архив")) {
                edit(ProfileEdit(archived: filter != "archived"))
            }
            Spacer()
            Button(model.t("Details", "Подробности")) {
                if let id = selected.first { model.showAccount(id) }
            }.disabled(selected.count != 1)
        }
        .controlSize(.small)
    }

    private func accountTable(_ matches: [Profile]) -> some View {
        GeometryReader { geometry in
            if geometry.size.width >= 570 {
                fullAccountTable(matches)
            } else {
                compactAccountTable(matches)
            }
        }
        .tableStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(.hidden)
    }

    private func fullAccountTable(_ matches: [Profile]) -> some View {
        Table(matches, selection: $selected) {
            TableColumn(model.t("Profile", "Профиль")) { profile in
                HStack(spacing: 8) {
                    Avatar(profile: profile, size: 23)
                    Text(profile.name).fontWeight(.medium).lineLimit(1).help(profile.name)
                }
            }.width(min: 115, ideal: 122)
            TableColumn(model.t("Workspace · plan", "Пространство · тариф")) { profile in
                let detail = [profile.workspace, profile.identity?.plan?.capitalized].compactMap { $0 }.joined(separator: " · ")
                Text(detail).foregroundStyle(Theme.muted).lineLimit(1).help(detail)
            }.width(min: 110, ideal: 124)
            TableColumn(model.t("Codex remaining", "Остаток Codex")) { profile in
                let result = model.workspace.snapshots[profile.id]?.pools.first(where: { $0.id == "codex" })?.windows.map {
                    QuotaLabels.percent(1 - $0.visibleUsed / 100, language: model.language)
                }.joined(separator: " / ")
                Text(result ?? "—").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            }.width(min: 85, ideal: 86)
            TableColumn(model.t("Status", "Статус")) { profile in
                ProfileStatus(profile: profile, quota: model.workspace.snapshots[profile.id])
            }.width(min: 100, ideal: 107)
            TableColumn("") { profile in
                detailsButton(profile)
            }.width(28)
        }
    }

    private func compactAccountTable(_ matches: [Profile]) -> some View {
        Table(matches, selection: $selected) {
            TableColumn(model.t("Profile", "Профиль")) { profile in
                HStack(spacing: 8) {
                    Avatar(profile: profile, size: 23)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name).fontWeight(.medium).lineLimit(1).help(profile.name)
                        ProfileStatus(profile: profile, quota: model.workspace.snapshots[profile.id])
                    }
                }
                .padding(.vertical, 3)
            }
            TableColumn("") { profile in
                detailsButton(profile)
            }.width(28)
        }
    }

    private func detailsButton(_ profile: Profile) -> some View {
        let open = model.inspectedProfileID == profile.id
        return Button { model.showAccount(profile.id) } label: {
            Image(systemName: open ? "info.circle.fill" : "info.circle")
                .foregroundStyle(open ? Theme.accent : Theme.foreground)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(model.t("Details", "Подробности") + " · " + profile.name)
        .help(model.t("Account details", "Подробности аккаунта"))
    }

    private func edit(_ changes: ProfileEdit) {
        let ids = selected
        if model.demo != nil {
            for index in model.workspace.profiles.indices where ids.contains(model.workspace.profiles[index].id) {
                if let monitor = changes.monitoring { model.workspace.profiles[index].monitoring = monitor }
                if let archived = changes.archived { model.workspace.profiles[index].archived = archived }
                if let tags = changes.tags { model.workspace.profiles[index].tags = tags }
            }
            selected.removeAll()
            return
        }
        model.perform {
            _ = try await model.call(.profileEdit, ["ids": .array(ids.map(model.id)), "changes": JSON.encode(changes)])
            selected.removeAll()
        }
    }
}

struct AccountInspector: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    @State private var confirmation: String?
    @State private var accountUsage = ""
    private var snapshot: QuotaSnapshot? { model.workspace.snapshots[profile.id] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .top, spacing: 8) {
                    Text(profile.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("inspected-profile")
                    Spacer(minLength: 2)
                    Button { model.inspectedProfileID = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(WorkButtonStyle(kind: .quiet))
                        .accessibilityLabel(model.t("Close details", "Закрыть подробности"))
                }
                if let email = profile.identity?.email { Text(email).foregroundStyle(.secondary).textSelection(.enabled) }
                if !profile.tags.isEmpty { Text(profile.tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                ProfileCard(profile: profile, showsIdentity: false)
                if let snapshot {
                    Text(model.t("Last snapshot", "Последний снимок") + " · " + snapshot.capturedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).monospacedDigit()
                    if let issue = snapshot.issue { Text(issueLabel(issue)).font(.caption).foregroundStyle(.secondary) }
                    ForEach(snapshot.pools) { pool in
                        if let balance = pool.creditBalance, snapshot.confirmed {
                            Text(model.t("Reported credit balance", "Баланс по данным провайдера") + " · " + balance).font(.caption)
                        }
                    }
                    if let amount = snapshot.resetCredits {
                        Text(model.t("Saved resets", "Сохранённые сбросы") + " · \(amount)").font(.caption)
                        if amount > 0 && model.demo == nil {
                            Button(model.t("Use a reset…", "Использовать сброс…")) { confirmation = "reset" }
                        }
                    }
                }
                if profile.eligibleForWork && model.active?.id != profile.id {
                    let title = model.selectedFor == .embedded ? model.t("Use for Built-in", "Выбрать для встроенного Codex") :
                        model.t("Use for ", "Выбрать для ") + model.targetName(model.selectedFor)
                    Button(title) { model.choose(profile) }
                        .buttonStyle(WorkButtonStyle(kind: .primary))
                }
                Button(model.t("Edit profile", "Редактировать профиль")) { model.sheet = .edit(profile.id) }
                    .buttonStyle(WorkButtonStyle())
                if profile.authorization != .connected {
                    Button(model.t("Sign in", "Войти")) { model.sheet = profile.kind == .chatGPT ? .login(profile.id) : .api(profile.id) }
                        .buttonStyle(.borderedProminent)
                }
                if profile.kind == .chatGPT && profile.authorization == .connected {
                    Button(model.t("Review account usage", "Данные расхода аккаунта")) {
                        model.perform(profile: profile) {
                            let data = try await model.call(.accountUsage, ["id": model.id(profile.id)])
                            accountUsage = String(decoding: try Codec.encoder(pretty: true).encode(data), as: UTF8.self)
                        }
                    }
                    if !accountUsage.isEmpty { Text(accountUsage).font(.system(.caption2, design: .monospaced)).textSelection(.enabled) }
                    if model.workspace.settings.experimentalWorkspaces {
                        Button(model.t("Choose workspace…", "Выбрать рабочее пространство…")) { model.sheet = .workspace(profile.id) }
                    }
                    if profile.identity?.accountID != nil && profile.identity?.workspace != nil {
                        Button(model.t("Notify workspace owner…", "Уведомить владельца…")) { confirmation = "nudge" }
                    }
                    Link(model.t("Plan and credits", "Тариф и кредиты"), destination: URL(string: "https://chatgpt.com/#settings/Account")!)
                }
                if profile.kind != .chatGPT {
                    Button(model.t("Edit API settings", "Настройки API")) { model.sheet = .api(profile.id) }
                }
                if model.demo == nil {
                    Divider()
                    Button(model.t("Sign out…", "Выйти…")) { confirmation = "logout" }.disabled(profile.authorization != .connected)
                    Button(model.t("Remove profile…", "Удалить профиль…"), role: .destructive) { confirmation = "remove" }
                }
            }
            .padding(14)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("account-inspector")
        .confirmationDialog(model.t("Confirm for ", "Подтвердите для ") + profile.name, isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible) {
            if confirmation == "remove" {
                Button(model.t("Delete metadata", "Удалить метаданные"), role: .destructive) { confirm("remove") }
                Button(model.t("Sign out and delete", "Выйти и удалить"), role: .destructive) { confirm("removeLogout") }
            } else if let action = confirmation {
                Button(model.t("Confirm", "Подтвердить")) { confirm(action) }
            }
            Button(model.t("Cancel", "Отмена"), role: .cancel) { confirmation = nil }
        } message: {
            Text(confirmText(confirmation))
        }
    }

    private func issueLabel(_ issue: QuotaSnapshot.Issue) -> String {
        switch issue {
        case .empty: model.t("The provider returned an empty snapshot.", "Провайдер вернул пустой снимок.")
        case .missingWindow: model.t("Window values are absent.", "Значения окон отсутствуют.")
        case .requestFailed: model.t("The last request failed. Retry refresh.", "Последний запрос завершился ошибкой. Повторите обновление.")
        case .unsupported: model.t("Quota reads are unavailable in this runtime.", "Эта версия Codex не поддерживает чтение квот.")
        case .unknownSignal: model.t("The provider returned a new status.", "Провайдер вернул неизвестный статус.")
        case .unverified: model.t("This snapshot has an unverified workspace.", "Рабочее пространство снимка не подтверждено.")
        }
    }

    private func confirmText(_ value: String?) -> String {
        switch value {
        case "remove":
            let jobs = model.workspace.jobs.filter { $0.profileID == profile.id }
            let active = jobs.filter { $0.phase.holdsProject || $0.phase == .needsReview }.count
            return model.t("This removes Switchboard history. Active or unreviewed jobs", "История Switchboard будет удалена. Активные или непроверенные задачи") + " · \(active)/\(jobs.count)"
        case "reset": return model.t("Spend one available reset for this workspace.", "Использовать один доступный сброс для этого пространства.")
        case "nudge": return model.t("Ask Codex to send an email to this workspace’s owner.", "Codex отправит письмо владельцу этого рабочего пространства.")
        default: return model.t("Codex removes local access for this profile.", "Codex удалит локальный доступ к этому профилю.")
        }
    }

    private func confirm(_ value: String) {
        confirmation = nil
        model.perform(profile: profile) {
            let fields: [String: JSON] = ["id": model.id(profile.id)]
            switch value {
            case "reset":
                let result = try await model.call(.consumeReset, fields)
                model.message = result.string == "reset" || result.string == "alreadyRedeemed" ?
                    model.t("Reset confirmed by Codex.", "Codex подтвердил сброс.") : model.t("The provider did not apply a reset.", "Провайдер не применил сброс.")
            case "nudge":
                let result = try await model.call(.nudge, fields)
                model.message = result.string == "cooldown_active" ?
                    model.t("The owner was already notified recently.", "Недавно владелец уже получил уведомление.") :
                    model.t("The provider sent the notification.", "Провайдер отправил уведомление.")
            case "remove", "removeLogout":
                _ = try await model.call(.profileRemove, fields.merging(["logout": .bool(value == "removeLogout")]) { _, new in new })
            default: _ = try await model.call(.logout, fields)
            }
        }
    }
}
