import AppKit
import Domain
import SwiftUI

struct Overview: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var displayed: UUID?

    var body: some View {
        GeometryReader { canvas in
            let contentWidth = min(canvas.size.width, 1200) - 2 * Theme.pageInset
            ScrollView {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let profiles = model.visibleProfiles
                    VStack(alignment: .leading, spacing: Theme.spacing) {
                        PageHeader(title: model.t("Overview", "Обзор"), detail: summary(profiles, now: context.date)) {
                            if !profiles.isEmpty { pageActions }
                        }
                        if profiles.isEmpty {
                            onboarding
                        } else {
                            switchboard(profiles, now: context.date, width: contentWidth)
                            let preview = profiles.first { $0.id == displayed } ?? model.active ?? profiles.first
                            if contentWidth >= 562 {
                                // At 562 pt the quota and reset columns have 320 and 226 pt with a 16 pt gap.
                                HStack(alignment: .top, spacing: Theme.spacing) {
                                    quotaWindows(preview, now: context.date)
                                    resetList(profiles, now: context.date).frame(width: min(308, max(226, contentWidth * 0.35)))
                                }
                            } else {
                                quotaWindows(preview, now: context.date)
                                resetList(profiles, now: context.date)
                            }
                            if model.demo == nil && profiles.count == 1 { secondProfile }
                        }
                    }
                    .padding(Theme.pageInset)
                    .frame(maxWidth: 1200)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .accessibilityIdentifier("overview")
    }

    private var pageActions: some View {
        HStack(spacing: 8) {
            Button { model.refreshQuotas() } label: {
                Label(model.refreshing ? model.t("Refreshing…", "Обновление…") : model.t("Refresh", "Обновить"),
                      systemImage: "arrow.clockwise")
            }
            .buttonStyle(WorkButtonStyle())
            .disabled(model.refreshing)
            .accessibilityIdentifier("refresh-quotas")
            Button { model.sheet = .add } label: {
                Label(model.t("Add profile", "Добавить профиль"), systemImage: "plus")
            }
            .buttonStyle(WorkButtonStyle())
            .accessibilityIdentifier("add-profile")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func summary(_ profiles: [Profile], now: Date) -> String {
        guard !profiles.isEmpty else {
            return model.t("Profiles, quota windows and Codex launch targets.", "Профили, окна квот и цели запуска Codex.")
        }
        let connected = profiles.filter { $0.authorization == .connected }.count
        let attention = profiles.filter { model.needsAttention($0, at: now) }.count
        return model.t("Profiles connected", "Подключено") + " \(connected) / \(profiles.count)  ·  " +
            model.t("Need attention", "Требуют внимания") + " \(attention)"
    }

    private var onboarding: some View {
        VStack(alignment: .leading, spacing: Theme.spacing) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.t("Connect your first profile", "Подключите первый профиль"))
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(model.t("Each profile uses its own Codex home. Sign in to read its quota.",
                             "У каждого профиля свой каталог Codex. Войдите, чтобы получить квоту."))
                    .font(.callout).foregroundStyle(Theme.muted)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: model.runtime == nil ? "terminal" : "checkmark.circle")
                        .foregroundStyle(model.runtime == nil ? Theme.muted : Theme.good).frame(width: 18)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        SectionTitle(title: model.t("Codex runtime", "Codex CLI"))
                        Text(model.runtime.map { $0.version + " · " + $0.architectures.joined(separator: ", ") } ??
                             model.runtimeFailure.map(model.failure) ??
                             model.t("Locate the Codex executable in Settings.", "Укажите бинарник Codex в настройках."))
                            .font(.callout).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 4)
                    if model.runtime == nil {
                        Button(model.t("Choose runtime…", "Выбрать Codex…")) { model.section = .settings }
                            .buttonStyle(WorkButtonStyle(kind: .quiet))
                    }
                }
                .padding(12)
                panelRule
                Label(model.t("A second profile lets you compare quotas and switch targets.",
                              "Второй профиль позволит сравнивать квоты и переключаться между аккаунтами."),
                      systemImage: "person.2")
                    .font(.callout).foregroundStyle(Theme.muted)
                    .padding(12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.recessed(scheme), in: RoundedRectangle(cornerRadius: Theme.controlRadius))
            HStack(spacing: 8) {
                Button { model.sheet = .add } label: {
                    Label(model.t("Add profile", "Добавить профиль"), systemImage: "plus")
                }
                .buttonStyle(WorkButtonStyle(kind: .primary))
                .accessibilityIdentifier("add-profile")
                Button(model.t("Explore offline demo", "Открыть офлайн-демо")) { model.selectDemo(.nearLimit) }
                    .buttonStyle(WorkButtonStyle())
                    .accessibilityIdentifier("open-demo")
            }
        }
        .padding(Theme.pageInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel()
    }

    private var secondProfile: some View {
        HStack(spacing: 12) {
            Label(model.t("Connect a second profile to compare quota windows.", "Подключите второй профиль, чтобы сравнить квоты."),
                  systemImage: "person.2")
                .font(.callout)
            Spacer(minLength: 0)
            Button(model.t("Add profile", "Добавить профиль")) { model.sheet = .add }
                .buttonStyle(WorkButtonStyle(kind: .quiet))
        }
        .padding(.horizontal, Theme.spacing)
        .padding(.vertical, 8)
        .panel()
    }

    private func switchboard(_ profiles: [Profile], now: Date, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            activeRoute
            panelRule
            ProfileCarousel(profiles: profiles, displayed: $displayed, now: now,
                            columns: width - 2 * Theme.spacing >= 525 ? 3 : 2)
        }
        .padding(Theme.spacing)
        .panel()
    }

    private var activeRoute: some View {
        HStack(alignment: .center, spacing: 12) {
            if let profile = model.active {
                let detail = profileSubtitle(profile)
                Avatar(profile: profile, size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.t("Default profile", "Профиль по умолчанию"))
                        .font(.caption.weight(.medium)).foregroundStyle(Theme.muted)
                    Text(profile.name).font(.title2.weight(.semibold)).lineLimit(1)
                        .help(profile.name).accessibilityIdentifier("active-profile")
                    Text(detail).font(.caption).foregroundStyle(Theme.muted).lineLimit(1).help(detail)
                }
                .layoutPriority(1)
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    targetPicker
                    launchButton(profile)
                }
                .fixedSize(horizontal: true, vertical: false)
            } else {
                Image(systemName: "person.crop.circle.badge.plus").font(.title2)
                    .foregroundStyle(Theme.muted).frame(width: 42).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.t("Choose a default profile", "Выберите профиль по умолчанию")).font(.headline)
                    Text(model.t("Select a connected profile below.", "Выберите подключённый профиль ниже."))
                        .font(.caption).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 4)
                targetPicker
            }
        }
        .frame(minHeight: 46)
    }

    private func profileSubtitle(_ profile: Profile) -> String {
        let plan = profile.kind == .chatGPT ? profile.identity?.plan?.capitalized : nil
        return [profile.workspace, plan ?? model.billing(profile.kind)].compactMap { $0 }.joined(separator: " · ")
    }

    private var targetPicker: some View {
        Picker(model.t("Launch target", "Цель запуска"), selection: Bindable(model).selectedFor) {
            Text(model.t("Built-in", "Встроенный")).tag(Target.embedded)
            Text("Desktop").tag(Target.desktop)
            Text("CLI").tag(Target.cli)
        }
        .labelsHidden().pickerStyle(.segmented).frame(width: 222)
        .disabled(model.openingClient)
        .accessibilityIdentifier("launch-target")
    }

    private func launchButton(_ profile: Profile) -> some View {
        let accessIssue = profile.availability == .denied || profile.availability == .offline
        let needsSignIn = profile.authorization != .connected && !accessIssue
        let openTitle = switch model.selectedFor {
        case .cli: model.t("Open Codex CLI", "Открыть Codex CLI")
        case .desktop: model.t("Open Codex Desktop", "Открыть Codex Desktop")
        default: model.t("Open built-in Codex", "Открыть встроенный Codex")
        }
        return Button {
            if accessIssue { model.showAccount(profile.id) }
            else if needsSignIn { model.sheet = profile.kind == .chatGPT ? .login(profile.id) : .api(profile.id) }
            else if model.demo == nil && model.selectedFor == .desktop {
                model.choose(profile)
            }
            else if let project = model.workspace.projects.first {
                model.openProject(project, target: model.selectedFor)
            }
            else if model.demo == nil && model.selectedFor == .cli { model.choose(profile) }
            else { model.addProject(openIn: model.selectedFor) }
        } label: {
            Label(accessIssue ? model.t("Account details", "Подробности аккаунта") :
                    needsSignIn ? model.t("Sign in", "Войти") : openTitle,
                  systemImage: accessIssue ? "info.circle" : needsSignIn ? "person.badge.key" : "arrow.up.right")
                .fixedSize()
        }
        .buttonStyle(WorkButtonStyle(kind: .primary))
        .disabled(model.openingClient || (needsSignIn && model.demo != nil))
        .accessibilityIdentifier("open-in-codex")
    }

    private func quotaWindows(_ profile: Profile?, now: Date) -> some View {
        let snapshot = profile.flatMap { model.workspace.snapshots[$0.id] }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    SectionTitle(title: model.t("Quota remaining", "Остаток квоты"))
                    if let profile {
                        Text(profile.name).font(.caption).foregroundStyle(Theme.muted).lineLimit(1).help(profile.name)
                            .accessibilityIdentifier("quota-preview-profile")
                    }
                }
                Spacer(minLength: 4)
                if let profile {
                    Button { model.showAccount(profile.id) } label: { Image(systemName: "arrow.up.right") }
                        .buttonStyle(WorkButtonStyle(kind: .quiet))
                        .accessibilityLabel(model.t("Account details", "Подробности аккаунта") + " · " + profile.name)
                        .help(model.t("Account details", "Подробности аккаунта"))
                }
            }
            if let snapshot, !snapshot.windows.isEmpty {
                ForEach(snapshot.pools.filter { !$0.windows.isEmpty }) { pool in
                    VStack(alignment: .leading, spacing: 9) {
                        Text(pool.name).font(.caption.weight(.medium)).foregroundStyle(Theme.muted)
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: Theme.spacing) {
                                ForEach(pool.windows) { window in
                                    WindowReading(window: window, now: now).frame(minWidth: 124, maxWidth: .infinity)
                                }
                            }
                            VStack(spacing: 12) {
                                ForEach(pool.windows) { window in WindowReading(window: window, now: now) }
                            }
                        }
                    }
                }
            } else {
                Text(quotaUnavailable(profile))
                    .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let profile {
                panelRule
                HStack(spacing: 7) {
                    ProfileStatus(profile: profile, quota: snapshot, now: now)
                    Spacer(minLength: 4)
                    if let snapshot {
                        let caption = snapshotCaption(snapshot, now: now)
                        Text(caption).font(.caption).foregroundStyle(Theme.muted).monospacedDigit().lineLimit(1)
                            .help(caption)
                    }
                }
            }
        }
        .padding(Theme.spacing)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel()
    }

    private func snapshotCaption(_ snapshot: QuotaSnapshot, now: Date) -> String {
        let label = !snapshot.confirmed ? model.t("Unconfirmed", "Не подтверждён") :
            !snapshot.isFresh(at: now) ? model.t("Cached", "Из кеша") : model.t("Snapshot", "Снимок")
        return label + " · " + QuotaLabels.time(snapshot.capturedAt, now: now, language: model.language)
    }

    private func quotaUnavailable(_ profile: Profile?) -> String {
        if let profile {
            if profile.availability == .denied || profile.availability == .offline {
                return model.t("Open account details to check access.", "Откройте подробности аккаунта, чтобы проверить доступ.")
            }
            if profile.kind != .chatGPT {
                return model.t("Usage for this API project appears in Activity.", "Расход проекта API доступен в статистике.")
            }
            if profile.authorization != .connected {
                return model.t("Sign in to read the quota for this profile.", "Войдите, чтобы получить квоту профиля.")
            }
            if !profile.monitoring {
                return model.t("Enable monitoring in profile settings to read quotas.", "Включите мониторинг в настройках профиля, чтобы видеть квоты.")
            }
        }
        return model.t("No quota windows reported yet.", "Данные об окнах квот пока недоступны.")
    }

    private func resetList(_ profiles: [Profile], now: Date) -> some View {
        let resets = profiles.compactMap { profile -> (profile: Profile, window: QuotaWindow, date: Date)? in
            let windows = model.workspace.snapshots[profile.id]?.windows ?? []
            return windows.compactMap { window -> (Profile, QuotaWindow, Date)? in
                guard let date = window.resetsAt, date > now else { return nil }
                return (profile, window, date)
            }.min { $0.2 < $1.2 }
        }.sorted { $0.date < $1.date }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SectionTitle(title: model.t("Upcoming resets", "Ближайшие сбросы"))
                Spacer(minLength: 4)
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.muted).accessibilityHidden(true)
            }
            if resets.isEmpty {
                Text(model.t("No reset times reported.", "Время сброса пока неизвестно."))
                    .font(.callout).foregroundStyle(Theme.muted)
            }
            VStack(spacing: 0) {
                ForEach(Array(resets.prefix(4)), id: \.profile.id) { item in
                    if item.profile.id != resets.first?.profile.id { panelRule }
                    Button { model.showAccount(item.profile.id) } label: {
                        HStack(spacing: 8) {
                            Avatar(profile: item.profile, size: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.profile.name).font(.callout.weight(.medium)).lineLimit(1).help(item.profile.name)
                                Text(QuotaLabels.duration(item.window, language: model.language))
                                    .font(.caption).foregroundStyle(Theme.muted).lineLimit(1).monospacedDigit()
                            }
                            Spacer(minLength: 3)
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(QuotaLabels.time(item.date, now: now, language: model.language)).font(.callout.weight(.medium))
                                Text(QuotaLabels.relative(item.date, now: now, language: model.language))
                                    .font(.caption).foregroundStyle(Theme.muted)
                            }
                            .monospacedDigit().fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 4)
                        .frame(minHeight: 43)
                    }
                    .buttonStyle(RowButtonStyle())
                    .accessibilityIdentifier("reset-" + item.profile.name)
                }
            }
        }
        .padding(Theme.spacing)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel()
    }

    private var panelRule: some View {
        Rectangle().fill(Theme.border(scheme)).frame(height: 1).accessibilityHidden(true)
    }
}

private struct WindowReading: View {
    @Environment(AppModel.self) private var model
    let window: QuotaWindow
    let now: Date

    var body: some View {
        let remaining = 1 - window.visibleUsed / 100
        let tone = QuotaLabels.tone(window, warning: model.workspace.settings.warningPercent)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(QuotaLabels.percent(remaining, language: model.language))
                    .font(.system(.title, weight: .medium)).monospacedDigit()
                Spacer(minLength: 3)
                Text(QuotaLabels.duration(window, language: model.language))
                    .font(.caption).foregroundStyle(Theme.muted).monospacedDigit()
            }
            QuotaTrack(remaining: remaining, tone: tone)
            if let reset = window.resetsAt {
                Text(reset > now ? model.t("Resets ", "Сброс ") + QuotaLabels.time(reset, now: now, language: model.language) :
                        model.t("Awaiting reset confirmation", "Ожидает подтверждения сброса"))
                    .font(.caption).foregroundStyle(Theme.muted).monospacedDigit()
            } else {
                Text(model.t("Reset time unavailable", "Время сброса неизвестно"))
                    .font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ProfileCarousel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollWithGesture = false
    let profiles: [Profile]
    @Binding var displayed: UUID?
    let now: Date
    let columns: Int

    private var index: Int { profiles.firstIndex { $0.id == displayed } ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                SectionTitle(title: model.t("Profiles", "Профили"))
                Text(profiles.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                    .padding(.leading, 3)
                Spacer(minLength: 0)
                if model.selectedFor == .cli || model.selectedFor == .desktop,
                   profiles.indices.contains(index), profiles[index].id != model.active?.id {
                    let cli = model.selectedFor == .cli
                    Button(cli ? model.t("Use in CLI", "Выбрать для CLI") : model.t("Open in Desktop", "Открыть в Desktop")) {
                        activate(profiles[index])
                    }
                        .buttonStyle(WorkButtonStyle())
                        .disabled(model.openingClient)
                        .accessibilityIdentifier(cli ? "use-in-cli" : "use-in-desktop")
                }
                Text(model.t("Remaining quota", "Остаток квоты"))
                    .font(.caption).foregroundStyle(Theme.muted).padding(.trailing, 4)
                carouselControl(-1, symbol: "chevron.left", title: model.t("Previous profile", "Предыдущий профиль"))
                    .disabled(index <= 0)
                carouselControl(1, symbol: "chevron.right", title: model.t("Next profile", "Следующий профиль"))
                    .disabled(index >= profiles.count - 1)
            }
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(profiles) { profile in
                            let active = model.active?.id == profile.id
                            let previewed = displayed == profile.id
                            Button {
                                displayed = profile.id
                                activate(profile)
                            } label: {
                                ProfileChoice(profile: profile, active: active, previewed: previewed, now: now)
                            }
                            .buttonStyle(RowButtonStyle())
                            .disabled(model.openingClient)
                            .containerRelativeFrame(.horizontal, count: max(1, min(profiles.count, columns)), spacing: 8)
                            .id(profile.id)
                            .accessibilityIdentifier("pick-" + profile.name)
                            .accessibilityAddTraits(active ? [.isSelected] : [])
                            .help(profile.name + " · " + (profile.workspace ?? model.billing(profile.kind)))
                        }
                    }
                    .padding(.vertical, 1)
                }
                .scrollIndicators(.hidden)
                .focusable()
                .accessibilityIdentifier("profile-carousel")
                .onKeyPress(.leftArrow) { move(-1, gesture: false); return .handled }
                .onKeyPress(.rightArrow) { move(1, gesture: false); return .handled }
                .onKeyPress(.return) {
                    if profiles.indices.contains(index) { activate(profiles[index]) }
                    return .handled
                }
                .onChange(of: displayed, initial: true) { _, value in
                    guard let value else { return }
                    if scrollWithGesture && !reduceMotion {
                        withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) { reader.scrollTo(value, anchor: .center) }
                    } else { reader.scrollTo(value, anchor: .center) }
                    scrollWithGesture = false
                }
                .onChange(of: model.active?.id, initial: true) { resetPreview() }
                .onChange(of: model.selectedFor) { resetPreview() }
                .onChange(of: model.demo) { resetPreview() }
                .onChange(of: profiles.map(\.id)) { _, ids in
                    if let displayed, ids.contains(displayed) { return }
                    resetPreview()
                }
                .overlay {
                    HorizontalWheel { direction in move(direction, gesture: true) }.allowsHitTesting(false)
                }
            }
        }
    }

    private func resetPreview() {
        scrollWithGesture = false
        displayed = model.active?.id ?? profiles.first?.id
    }

    private func carouselControl(_ direction: Int, symbol: String, title: String) -> some View {
        Button { move(direction, gesture: false) } label: { Image(systemName: symbol).font(.callout.weight(.medium)) }
            .buttonStyle(WorkButtonStyle(kind: .quiet))
            .accessibilityLabel(title)
            .help(title)
            .accessibilityIdentifier(direction < 0 ? "previous-profile" : "next-profile")
    }

    private func activate(_ profile: Profile, launch: Bool = true) {
        if profile.eligibleForWork || model.demo != nil { model.choose(profile, launch: launch) }
        else if profile.availability == .denied || profile.availability == .offline { model.showAccount(profile.id) }
        else { model.sheet = profile.kind == .chatGPT ? .login(profile.id) : .api(profile.id) }
    }

    private func move(_ direction: Int, gesture: Bool) {
        let next = index + direction
        guard profiles.indices.contains(next) else { return }
        scrollWithGesture = gesture
        displayed = profiles[next].id
        if gesture && model.workspace.settings.swipeSelect { activate(profiles[next], launch: false) }
    }
}

private struct ProfileChoice: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .caption) private var quotaRowHeight: CGFloat = 20
    let profile: Profile
    let active: Bool
    let previewed: Bool
    let now: Date

    var body: some View {
        let snapshot = model.workspace.snapshots[profile.id]
        let windows = snapshot?.pools.first(where: { $0.id == "codex" })?.windows ?? []
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Avatar(profile: profile, size: 26)
                Text(profile.name).font(.callout.weight(.semibold)).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 3)
                if active {
                    Image(systemName: "checkmark.circle.fill").font(.callout).foregroundStyle(Theme.accent)
                        .accessibilityHidden(true)
                }
            }
            ProfileStatus(profile: profile, quota: snapshot, now: now)
            HStack(spacing: 10) {
                if windows.isEmpty {
                    Text("—").font(.caption).foregroundStyle(Theme.muted)
                        .accessibilityLabel(model.t("No quota window", "Нет данных окна квоты"))
                } else {
                    ForEach(windows.prefix(2)) { window in compactWindow(window) }
                }
            }
            .frame(minHeight: quotaRowHeight, alignment: .leading)
            .padding(.top, 4)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(previewed ? Theme.accent.opacity(0.075) : Theme.recessed(scheme), in: shape)
        .overlay {
            shape.strokeBorder(previewed ? Theme.accent.opacity(contrast == .increased ? 1 : 0.7) :
                Theme.border(scheme, increase: contrast == .increased), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contentShape(shape)
        .accessibilityElement(children: .combine)
    }

    private func compactWindow(_ window: QuotaWindow) -> some View {
        let left = 1 - window.visibleUsed / 100
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) {
                Text(QuotaLabels.duration(window, language: model.language, compact: true))
                    .foregroundStyle(Theme.muted).lineLimit(1)
                Spacer(minLength: 0)
                Text(QuotaLabels.percent(left, language: model.language)).fontWeight(.medium)
            }
            .font(.caption).monospacedDigit()
            QuotaTrack(remaining: left, tone: QuotaLabels.tone(window, warning: model.workspace.settings.warningPercent), height: 3)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(model.t("Remaining quota", "Остаток квоты"))
    }
}

struct HorizontalWheel: NSViewRepresentable {
    let action: (Int) -> Void

    func makeNSView(context: Context) -> WheelView {
        let view = WheelView()
        view.action = action
        return view
    }

    func updateNSView(_ view: WheelView, context: Context) { view.action = action }

    @MainActor
    final class WheelView: NSView {
        var action: ((Int) -> Void)?
        private var token: Any?
        private var distance: CGFloat = 0
        private var startedHere = false
        private var scrollingHorizontally: Bool?

        override func viewDidMoveToWindow() {
            if let token { NSEvent.removeMonitor(token); self.token = nil }
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window == self.window else { return event }
                if !event.momentumPhase.isEmpty { return self.scrollingHorizontally == true ? nil : event }
                guard !event.phase.isEmpty else { return event }
                if event.phase == .began {
                    self.startedHere = self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                    self.distance = 0
                    self.scrollingHorizontally = nil
                }
                guard self.startedHere else { return event }
                if event.phase == .ended || event.phase == .cancelled {
                    self.startedHere = false
                    let horizontal = self.scrollingHorizontally == true
                    if event.phase == .ended && horizontal && abs(self.distance) > 25 {
                        self.action?(self.distance < 0 ? 1 : -1)
                    }
                    return horizontal ? nil : event
                }
                let x = event.scrollingDeltaX
                let y = event.scrollingDeltaY
                if self.scrollingHorizontally == nil, x != 0 || y != 0 {
                    self.scrollingHorizontally = abs(x) > abs(y)
                }
                guard self.scrollingHorizontally == true else { return event }
                self.distance += x
                return nil
            }
        }
    }
}
