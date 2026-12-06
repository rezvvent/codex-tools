import AppKit
import Domain
import SwiftUI

enum Theme {
    static let pageInset: CGFloat = 24
    static let spacing: CGFloat = 16
    static let sheetInset: CGFloat = 8
    static let sheetRadius: CGFloat = 16
    static let panelRadius: CGFloat = 12
    static let controlRadius: CGFloat = 7
    static let controlHeight: CGFloat = 34

    static let accent = adaptive(0x5149B5, 0xABA3F7)
    static let foreground = adaptive(0x232226, 0xF5F3F4)
    static let muted = adaptive(0x615E66, 0xB6B2BD)
    static let good = adaptive(0x236849, 0x8AD0AD)
    static let warning = adaptive(0x8B5219, 0xF1BD7C)
    static let danger = adaptive(0xA23542, 0xFFA0A8)

    static func fill(_ scheme: ColorScheme) -> Color {
        color(scheme == .dark ? 0x1D1C20 : 0xFCFBF8)
    }

    static func rail(_ scheme: ColorScheme) -> Color {
        color(scheme == .dark ? 0x161519 : 0xF0EFEC)
    }

    static func surface(_ scheme: ColorScheme) -> Color {
        color(scheme == .dark ? 0x252429 : 0xFFFFFF)
    }

    static func recessed(_ scheme: ColorScheme) -> Color {
        color(scheme == .dark ? 0x2D2B31 : 0xF5F3EF)
    }

    static func selection(_ scheme: ColorScheme) -> Color {
        color(scheme == .dark ? 0x343238 : 0xE7E4DF)
    }

    static func border(_ scheme: ColorScheme, increase: Bool = false) -> Color {
        if increase { return color(scheme == .dark ? 0x77747E : 0x918E87) }
        return color(scheme == .dark ? 0x3B3941 : 0xE6E2DD)
    }

    static func controlBorder(_ scheme: ColorScheme) -> Color {
        color(scheme == .dark ? 0x514F58 : 0xD6D2CB)
    }

    static func track(_ scheme: ColorScheme) -> Color {
        color(scheme == .dark ? 0x4A4751 : 0xE9E6E0)
    }

    private static func color(_ rgb: UInt32) -> Color { Color(nsColor: srgb(rgb)) }

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            srgb(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)
        })
    }

    nonisolated private static func srgb(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: Double(rgb >> 16 & 255) / 255, green: Double(rgb >> 8 & 255) / 255,
                blue: Double(rgb & 255) / 255, alpha: 1)
    }

    static func tone(_ key: String) -> Color {
        switch key {
        case "teal": adaptive(0x276862, 0x9BD1C8)
        case "amber": warning
        case "rose": adaptive(0x904661, 0xE5A5BB)
        case "slate": muted
        default: accent
        }
    }

    static func status(_ state: QuotaSnapshot.State?) -> Color {
        switch state {
        case .warning: warning
        case .exhausted: danger
        case .available: good
        case .awaiting: accent
        default: muted
        }
    }
}

struct Panel: ViewModifier {
    @Environment(\.colorScheme) var scheme
    @Environment(\.colorSchemeContrast) var contrast
    var emphasized = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
        content
            .background(Theme.surface(scheme), in: shape)
            .overlay {
                shape.strokeBorder(emphasized ? Theme.accent.opacity(contrast == .increased ? 1 : 0.62) :
                    Theme.border(scheme, increase: contrast == .increased), lineWidth: 1).allowsHitTesting(false)
            }
    }
}

extension View {
    func panel(emphasized: Bool = false) -> some View { modifier(Panel(emphasized: emphasized)) }
}

struct BrandMark: View {
    @Environment(\.colorScheme) private var scheme
    var size: CGFloat = 32

    var body: some View {
        Canvas { context, bounds in
            let unit = bounds.width / 32
            let foreground = scheme == .dark ? Theme.rail(.dark) : .white
            let route = Path { path in
                path.move(to: CGPoint(x: 8 * unit, y: 21 * unit))
                path.addLine(to: CGPoint(x: 13 * unit, y: 21 * unit))
                path.addQuadCurve(to: CGPoint(x: 19 * unit, y: 11 * unit), control: CGPoint(x: 16 * unit, y: 21 * unit))
                path.addLine(to: CGPoint(x: 24 * unit, y: 11 * unit))
            }
            context.stroke(route, with: .color(foreground), style: StrokeStyle(lineWidth: 1.8 * unit, lineCap: .round))
            for point in [CGPoint(x: 8, y: 21), CGPoint(x: 24, y: 11), CGPoint(x: 24, y: 21)] {
                let center = CGRect(x: (point.x - 1.75) * unit, y: (point.y - 1.75) * unit, width: 3.5 * unit, height: 3.5 * unit)
                context.fill(Path(ellipseIn: center), with: .color(foreground))
            }
        }
        .frame(width: size, height: size)
        .background(Theme.accent, in: RoundedRectangle(cornerRadius: size / 4))
        .accessibilityHidden(true)
    }
}

struct Avatar: View {
    let profile: Profile
    var size: CGFloat = 42

    var body: some View {
        let initial = String(profile.name.split(separator: " ").prefix(2).compactMap(\.first)).uppercased()
        Text(initial.isEmpty ? "C" : initial)
            .font(.system(size: max(10, size * 0.34), weight: .semibold))
            .foregroundStyle(Theme.tone(profile.color))
            .frame(width: size, height: size)
            .background(Theme.tone(profile.color).opacity(0.13), in: RoundedRectangle(cornerRadius: size * 0.26))
            .accessibilityHidden(true)
    }
}

struct PageHeader<Actions: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 16) {
                heading
                Spacer(minLength: 12)
                actions
            }
            VStack(alignment: .leading, spacing: 14) {
                heading
                actions
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(.title, weight: .semibold)).tracking(-0.55).accessibilityAddTraits(.isHeader)
            if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(Theme.muted) }
        }
    }
}

struct WorkButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, quiet }
    var kind = Kind.secondary

    func makeBody(configuration: Configuration) -> some View {
        Control(configuration: configuration, kind: kind)
    }

    private struct Control: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        @State private var hovered = false
        let configuration: Configuration
        let kind: Kind

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.controlRadius)
            configuration.label
                .font(.callout.weight(.medium))
                .foregroundStyle(ink)
                .padding(.horizontal, kind == .quiet ? 8 : 12)
                .frame(minWidth: Theme.controlHeight, minHeight: Theme.controlHeight)
                .background(fill, in: shape)
                .overlay {
                    shape.strokeBorder(focused ? Theme.accent : edge, lineWidth: focused ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .contentShape(shape)
                .onHover { hovered = $0 }
        }

        private var ink: Color {
            guard enabled else { return Theme.muted }
            return kind == .primary ? Theme.surface(scheme) : Theme.foreground
        }

        private var fill: Color {
            guard enabled else { return kind == .quiet ? .clear : Theme.recessed(scheme) }
            if kind == .primary { return Theme.foreground.opacity(configuration.isPressed ? 0.77 : hovered ? 0.90 : 1) }
            if configuration.isPressed { return Theme.selection(scheme) }
            if hovered { return Theme.recessed(scheme) }
            return kind == .secondary ? Theme.surface(scheme) : .clear
        }

        private var edge: Color {
            guard kind == .secondary else { return .clear }
            return contrast == .increased ? Theme.border(scheme, increase: true) : Theme.controlBorder(scheme)
        }
    }
}

struct RowButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        Row(label: configuration.label, selected: selected, pressed: configuration.isPressed, scheme: scheme)
    }

    private struct Row<Label: View>: View {
        @Environment(\.isFocused) private var focused
        @State private var hovered = false
        let label: Label
        let selected: Bool
        let pressed: Bool
        let scheme: ColorScheme

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.controlRadius)
            label
                .background(pressed || selected ? Theme.selection(scheme) : hovered ? Theme.recessed(scheme) : .clear, in: shape)
                .overlay {
                    if focused { shape.strokeBorder(Theme.accent, lineWidth: 2).allowsHitTesting(false) }
                    else if pressed { shape.fill(Theme.foreground.opacity(0.06)).allowsHitTesting(false) }
                    else if hovered && !selected { shape.strokeBorder(Theme.controlBorder(scheme), lineWidth: 1).allowsHitTesting(false) }
                }
                .contentShape(shape)
                .onHover { hovered = $0 }
        }
    }
}

struct StatusMark: View {
    let title: String
    let symbol: String
    let tone: Color
    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(tone)
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
    }
}

struct ProfileStatus: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    let quota: QuotaSnapshot?
    var now: Date = .now

    var body: some View {
        let data = status
        StatusMark(title: data.0, symbol: data.1, tone: data.2)
    }

    private var status: (String, String, Color) {
        if profile.archived { return (model.t("Archived", "В архиве"), "archivebox", Theme.muted) }
        if profile.availability == .denied { return (model.t("Access denied", "Доступ запрещён"), "lock.shield", Theme.danger) }
        if profile.authorization != .connected { return (model.t("Sign-in required", "Требуется вход"), "person.badge.key", Theme.warning) }
        if profile.availability == .offline { return (model.t("Temporarily unavailable", "Временно недоступен"), "wifi.slash", Theme.warning) }
        if !profile.monitoring { return (model.t("Monitoring off", "Мониторинг выключен"), "pause.circle", Theme.muted) }
        if profile.kind != .chatGPT { return (model.t("Connected", "Подключён"), "checkmark.circle", Theme.muted) }
        let state = quota?.state(at: now, threshold: model.workspace.settings.warningPercent)
        return switch state {
        case .available: (model.t("Available", "Доступно"), "checkmark.circle", Theme.muted)
        case .warning: (model.t("Near limit", "Лимит близок"), "exclamationmark.triangle", Theme.warning)
        case .exhausted: (model.t("Exhausted", "Исчерпано"), "xmark.circle", Theme.danger)
        case .awaiting: (model.t("Awaiting update", "Ожидание обновления"), "arrow.clockwise.circle", Theme.accent)
        case .stale: (model.t("Stale snapshot", "Данные устарели"), "clock.badge.exclamationmark", Theme.warning)
        case .unavailable: (model.t("Quota unavailable", "Квота недоступна"), "questionmark.circle", Theme.muted)
        case nil: (model.t("Connected", "Подключён"), "checkmark.circle", Theme.muted)
        }
    }
}

struct Meter: View {
    @Environment(AppModel.self) private var model
    let window: QuotaWindow
    let now: Date

    var body: some View {
        let used = window.visibleUsed / 100
        let left = QuotaLabels.percent(1 - used, language: model.language)
        let tone = QuotaLabels.tone(window, warning: model.workspace.settings.warningPercent)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(QuotaLabels.duration(window, language: model.language)).foregroundStyle(Theme.muted)
                Spacer(minLength: 3)
                Text(model.t("Left", "Осталось") + " " + left).fontWeight(.semibold)
            }
            .font(.caption).monospacedDigit()
            QuotaTrack(remaining: 1 - used, tone: tone, height: 5)
            HStack(spacing: 6) {
                Text(model.t("Used", "Использовано") + " " + QuotaLabels.percent(used, language: model.language))
                Spacer(minLength: 3)
                if let reset = window.resetsAt {
                    Text(reset > now ? model.t("Resets ", "Сброс ") + QuotaLabels.time(reset, now: now, language: model.language) :
                            model.t("Awaiting reset confirmation", "Ожидает подтверждения сброса"))
                }
            }
            .font(.caption).foregroundStyle(Theme.muted).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

struct QuotaTrack: View {
    @Environment(\.colorScheme) private var scheme
    let remaining: Double
    let tone: Color
    var height: CGFloat = 7

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(Theme.track(scheme))
                .overlay(alignment: .leading) {
                    Capsule().fill(tone).frame(width: geometry.size.width * remaining)
                }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

enum QuotaLabels {
    static func percent(_ value: Double, language: AppLanguage) -> String {
        value.formatted(.percent.precision(.fractionLength(0)).locale(language.locale))
    }

    static func duration(_ window: QuotaWindow, language: AppLanguage, compact: Bool = false) -> String {
        guard let minutes = window.minutes else {
            if window.id == .primary {
                return compact ? language.text("Primary", "Основное") : language.text("Primary window", "Основное окно")
            }
            return compact ? language.text("Secondary", "Доп.") : language.text("Secondary window", "Дополнительное окно")
        }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 2
        formatter.unitsStyle = compact ? .abbreviated : .short
        var calendar = Calendar.current
        calendar.locale = language.locale
        formatter.calendar = calendar
        return formatter.string(from: Double(minutes) * 60) ?? "\(minutes) min"
    }

    static func time(_ date: Date, now: Date, language: AppLanguage) -> String {
        let locale = language == .en ? Locale(identifier: "en_GB") : language.locale
        let clock = Date.FormatStyle.dateTime.hour().minute().locale(locale)
        if Calendar.current.isDate(date, inSameDayAs: now) { return date.formatted(clock) }
        let short = clock.month(.abbreviated).day()
        return date.formatted(Calendar.current.isDate(date, equalTo: now, toGranularity: .year) ? short : short.year())
    }

    static func relative(_ date: Date, now: Date, language: AppLanguage) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = language.locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func tone(_ window: QuotaWindow, warning: Int) -> Color {
        if window.visibleUsed >= 100 { return Theme.danger }
        if window.visibleUsed >= Double(warning) { return Theme.warning }
        return Theme.accent
    }
}

struct BlankState: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Image(systemName: icon).font(.title2).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .panel()
    }
}

struct SectionTitle: View {
    let title: String
    var body: some View {
        Text(title).font(.system(.headline, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }
}
