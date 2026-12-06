import AppKit
import Domain
import Darwin
import QuotaService
import ServiceManagement
import Storage
import SwiftUI
import SwitchboardCore
import UserNotifications

enum Notifications {
    nonisolated static func deliver(_ notice: QuotaNotice) async {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        let language = AppLanguage.resolve(UserDefaults.standard.string(forKey: AppLanguage.preferenceKey))
        content.title = notice.profile
        content.body = switch notice.kind {
        case .warning: language.text("This profile is approaching its quota.", "Квота скоро закончится.")
        case .blocked: language.text("The provider confirmed exhaustion.", "Провайдер подтвердил исчерпание квоты.")
        case .recovered: language.text("The provider confirmed recovery.", "Провайдер подтвердил восстановление квоты.")
        case .signIn: language.text("Sign in to this profile again.", "Войдите в профиль снова.")
        case .switched: language.text("Selected for separate work. Existing sessions keep their profile.", "Профиль выбран для отдельной работы. Предыдущие сессии сохранены.")
        }
        if let date = notice.resetsAt {
            content.body += " " + language.text("Reset ", "Сброс ") + date.formatted(.dateTime.hour().minute().locale(language.locale)) + "."
        }
        content.sound = .default
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString,
                                                                                content: content, trigger: nil))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?
    private var polling: Task<Void, Never>?
    private var wakeObserver: (any NSObjectProtocol)?
    private var closing = false

    func bind(_ model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        polling = Task { await model.run() }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                         object: nil, queue: .main) { [weak model] _ in
            Task { @MainActor in model?.wake() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !closing, let model else { return .terminateNow }
        closing = true
        polling?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        Task {
            await model.terminate()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

public struct SwitchboardApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @AppStorage("switchboard-appearance") private var appearance = "system"
    @AppStorage("switchboard-update-channel") private var updateChannel = "stable"
    @AppStorage("switchboard-automatic-updates") private var autoUpdate = true
    @Environment(\.openWindow) private var openWindow

    public init() {}

    public var body: some Scene {
        Window("Codex Switchboard", id: "main") {
            RootView(model: model)
                .environment(model)
                .environment(\.locale, model.language.locale)
                .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
                .frame(minWidth: 850, minHeight: 610)
                .onAppear { appDelegate.bind(model) }
                .task(id: updateChannel + String(autoUpdate)) {
                    guard autoUpdate, Updates.isConfigured, model.demo == nil else { return }
                    while !Task.isCancelled {
                        if let available = try? await Updates.check(channel: updateChannel) {
                            model.message = model.t("Signed update available in Settings · ", "Подписанное обновление доступно в настройках · ") + available.version
                        }
                        do { try await Task.sleep(for: .seconds(86_400)) } catch { return }
                    }
                }
                .background(WindowProbe { LaunchBenchmark.report(model) })
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if model.demo == nil { Task { await model.refresh() } }
                }
        }
        .defaultSize(width: 1130, height: 760)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(after: .newItem) {
                Button(model.t("Add Profile", "Добавить профиль")) { model.sheet = .add }
                    .keyboardShortcut("n")
                Button(model.t("Find Profile", "Найти профиль")) { model.sheet = .palette }
                    .keyboardShortcut("k")
                Button(model.t("Refresh Quota", "Обновить квоты")) { model.refreshQuotas() }
                    .keyboardShortcut("r")
                Button(model.t("Open Settings", "Открыть настройки")) { model.section = .settings }
                    .keyboardShortcut(",")
            }
        }

        MenuBarExtra {
            let active = model.selection(.embedded)
            Text(active.map { $0.name + " · " + ( $0.workspace ?? model.billing($0.kind)) }
                 ?? model.t("Choose a Codex profile", "Выберите профиль Codex"))
            if let active, let next = model.workspace.snapshots[active.id]?.windows.compactMap(\.resetsAt).filter({ $0 > .now }).min() {
                Text(model.t("Next reset ", "Следующий сброс ") + next.formatted(.dateTime.hour().minute().locale(model.language.locale)))
            }
            Divider()
            ForEach(model.visibleProfiles.prefix(15)) { profile in
                Button {
                    model.selectedFor = .embedded
                    model.choose(profile)
                } label: {
                    Label(profile.name + " · " + (profile.workspace ?? model.billing(profile.kind)), systemImage: menuStatus(profile))
                }
                .disabled(model.demo == nil && !profile.eligibleForWork)
            }
            Divider()
            Button(model.t("Open Switchboard", "Открыть Switchboard")) {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button(model.t("Refresh Quota", "Обновить квоты")) { model.refreshQuotas() }
            Button(model.t("Quit", "Завершить")) { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            Label("Codex Switchboard", systemImage: "switch.2")
        }
    }
    private func menuStatus(_ profile: Profile) -> String {
        if profile.authorization != .connected { return "person.badge.key" }
        if profile.availability == .denied { return "lock.shield" }
        if profile.availability == .offline { return "wifi.slash" }
        return switch model.workspace.snapshots[profile.id]?.state(threshold: model.workspace.settings.warningPercent) {
        case .warning: "exclamationmark.triangle"
        case .exhausted: "xmark.circle"
        case .awaiting, .stale: "clock.arrow.circlepath"
        default: "checkmark.circle"
        }
    }

}

public enum SwitchboardEntry {
    @MainActor public static func run() {
        if ProcessInfo.processInfo.arguments.contains("--background-owner") {
            Task.detached {
                do {
                    try await ServiceLoop.serve(paths: WorkspacePaths(), mode: .loginAgent, notice: Notifications.deliver)
                    Darwin.exit(0)
                } catch { Darwin.exit(1) }
            }
            dispatchMain()
        }
        LaunchBenchmark.begin()
        NSApplication.shared.setActivationPolicy(.regular)
        SwitchboardApplication.main()
    }
}

private struct WindowProbe: NSViewRepresentable {
    let report: () -> Void

    func makeNSView(context: Context) -> LaunchView {
        let view = LaunchView()
        view.report = report
        return view
    }

    func updateNSView(_ view: LaunchView, context: Context) { view.report = report }

    final class LaunchView: NSView {
        var report: (() -> Void)?

        override func viewDidMoveToWindow() {
            if window != nil { DispatchQueue.main.async { [weak self] in self?.report?() } }
        }
    }
}

@MainActor
private enum LaunchBenchmark {
    private static let requested = ProcessInfo.processInfo.arguments.contains("--benchmark") &&
        ProcessInfo.processInfo.arguments.contains("--demo")
    private static var started: ContinuousClock.Instant?

    static func begin() {
        if requested { started = .now }
    }

    static func report(_ model: AppModel) {
        guard let started, let previous = model.active, let candidate = model.visibleProfiles.first(where: { $0.id != previous.id }) else { return }
        self.started = nil
        let arrival = ContinuousClock.now
        var switches: [Double] = []
        for index in 0..<20 {
            let beginning = ContinuousClock.now
            model.choose(index.isMultiple(of: 2) ? candidate : previous)
            switches.append(milliseconds(beginning.duration(to: .now)))
        }
        let result: [String: JSON] = [
            "windowAttachmentMilliseconds": .number(milliseconds(started.duration(to: arrival))),
            "cachedSelectionMedianMilliseconds": .number(switches.sorted()[switches.count / 2]),
            "profiles": .integer(Int64(model.visibleProfiles.count))
        ]
        if let data = try? Codec.encoder().encode(result) { FileHandle.standardOutput.write(data + Data([10])) }
        Darwin.exit(0)
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}
