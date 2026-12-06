import Domain
import SwiftUI

struct RootView: View {
    @Bindable var model: AppModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private let sidebarWidth: CGFloat = 216

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            HStack(spacing: 0) {
                sidebar.frame(width: sidebarWidth)
                VStack(spacing: 0) {
                    if model.loading { loading }
                    else { page }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Theme.fill(scheme))
                .clipShape(sheet)
                .overlay {
                    sheet.strokeBorder(Theme.border(scheme, increase: contrast == .increased), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .bottomTrailing) {
                    if let issue = model.issue { notice(issue, failure: true) }
                    else if let message = model.message { notice(message, failure: false) }
                }
                .padding([.trailing, .bottom], Theme.sheetInset)
            }
        }
        .background(Theme.rail(scheme))
        .foregroundStyle(Theme.foreground)
        .tint(Theme.accent)
        .sheet(item: $model.sheet) { modal in
            ModalBody(modal: modal).environment(model).tint(Theme.accent)
        }
    }

    private var sheet: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.sheetRadius, style: .continuous) }

    @ViewBuilder private var page: some View {
        switch model.section {
        case .overview: Overview()
        case .accounts: Accounts()
        case .projects: Projects()
        case .rules: RulesView()
        case .gateway: GatewayView()
        case .activity: ActivityView()
        case .settings: Preferences()
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                BrandMark()
                Text("Codex Switchboard").font(.callout.weight(.semibold))
            }
            .padding(.leading, Theme.spacing)
            .frame(width: sidebarWidth, alignment: .leading)

            ViewThatFits(in: .horizontal) {
                toolbarContents(compact: false)
                toolbarContents(compact: true)
            }
            .padding(.leading, Theme.pageInset)
            .padding(.trailing, Theme.pageInset + Theme.sheetInset)
        }
        .frame(height: 50)
    }

    private func toolbarContents(compact: Bool) -> some View {
        HStack(spacing: 10) {
            if let demo = model.demo { demoControls(demo, compact: compact) }
            else if let active = model.active {
                Label(active.workspace ?? active.name, systemImage: "square.stack")
                    .font(.callout).foregroundStyle(Theme.muted)
                    .lineLimit(1).help(active.workspace ?? active.name)
            }
            Spacer(minLength: 0)
            Button { model.sheet = .palette } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    if !compact {
                        Text(model.t("Find profile", "Найти профиль"))
                        Text("⌘K").font(.caption).foregroundStyle(Theme.muted).accessibilityHidden(true)
                    }
                }
                .fixedSize()
            }
            .buttonStyle(WorkButtonStyle())
            .accessibilityLabel(model.t("Find profile", "Найти профиль"))
            .accessibilityIdentifier("find-profile")
            .help(model.t("Find a profile (⌘K)", "Найти профиль (⌘K)"))
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 3) {
                ForEach([Section.overview, .accounts, .projects]) { destination in navigation(destination) }
            }
            rule
            VStack(spacing: 3) {
                ForEach([Section.rules, .gateway, .activity]) { destination in navigation(destination) }
            }
            Spacer(minLength: 10)
            navigation(.settings)
            rule
            Label(model.status?.gateway.port == nil ? model.t("Zero-proxy mode", "Режим без прокси") :
                    model.t("Gateway running", "Шлюз запущен"),
                  systemImage: model.status?.gateway.port == nil ? "bolt.slash" : "bolt.fill")
                .font(.caption)
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func navigation(_ destination: Section) -> some View {
        let selected = model.section == destination
        return Button { model.section = destination } label: {
            HStack(spacing: 10) {
                Image(systemName: destination.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.muted)
                    .frame(width: 19)
                    .accessibilityHidden(true)
                Text(model.t(destination.name)).font(.callout.weight(selected ? .semibold : .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.foreground)
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
        }
        .buttonStyle(RowButtonStyle(selected: selected))
        .accessibilityIdentifier("nav-" + destination.id)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var rule: some View {
        Rectangle().fill(Theme.border(scheme)).frame(height: 1)
            .padding(.horizontal, 10).accessibilityHidden(true)
    }

    private func demoControls(_ scenario: DemoScenario, compact: Bool) -> some View {
        HStack(spacing: 9) {
            HStack(spacing: 5) {
                Image(systemName: "play.square").accessibilityHidden(true)
                Text(compact ? model.t("Demo", "Демо") : model.t("Offline demo", "Офлайн-демо"))
            }
            .font(.caption.weight(.medium)).foregroundStyle(Theme.muted)
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(model.t("Offline demo", "Офлайн-демо"))
            Picker(model.t("Scenario", "Сценарий"), selection: Binding<String>(
                get: { scenario.rawValue },
                set: { if let next = DemoScenario(rawValue: $0) { model.selectDemo(next) } }
            )) {
                ForEach(DemoScenario.allCases) { item in Text(demoName(item)).tag(item.rawValue) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("demo-scenario")
            Button(model.t("Real profiles", "Реальные профили")) { model.leaveDemo() }
                .buttonStyle(WorkButtonStyle(kind: .quiet))
                .fixedSize()
        }
    }

    private func demoName(_ scenario: DemoScenario) -> String {
        switch scenario {
        case .nearLimit: model.t("Near limit", "Лимит близок")
        case .exhausted: model.t("Quota exhausted", "Лимит исчерпан")
        case .recovered: model.t("Access recovered", "Доступ восстановился")
        case .signIn: model.t("Sign-in required", "Требуется вход")
        }
    }

    private var loading: some View {
        VStack(alignment: .leading, spacing: Theme.spacing) {
            PageHeader(title: model.t(model.section.name), detail: "") { EmptyView() }
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(model.t("Opening workspace…", "Открывается рабочее пространство…"))
                    .font(.callout).foregroundStyle(Theme.muted)
            }
            .padding(Theme.spacing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panel()
        }
        .padding(Theme.pageInset)
    }

    private func notice(_ value: String, failure: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius)
        return HStack(spacing: 8) {
            Image(systemName: failure ? "exclamationmark.triangle" : "checkmark.circle")
                .foregroundStyle(failure ? Theme.warning : Theme.good).accessibilityHidden(true)
            Text(value).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                model.issue = nil
                model.message = nil
            } label: { Image(systemName: "xmark").imageScale(.small) }
            .buttonStyle(WorkButtonStyle(kind: .quiet))
            .accessibilityLabel(model.t("Dismiss message", "Закрыть сообщение"))
        }
        .padding(.leading, Theme.spacing)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background((failure ? Theme.warning : Theme.good).opacity(0.08), in: shape)
        .background(Theme.surface(scheme), in: shape)
        .overlay {
            shape.strokeBorder(Theme.border(scheme, increase: contrast == .increased), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: 470)
        .padding(Theme.spacing)
        .accessibilityIdentifier("workspace-notice")
    }
}
