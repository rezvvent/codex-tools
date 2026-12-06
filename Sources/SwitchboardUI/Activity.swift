import AppKit
import Charts
import Domain
import Storage
import SwiftUI
import SwitchboardCore

struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @State private var range = 24
    @State private var source = "all"
    @State private var profile: UUID?
    @State private var client: UUID?
    @State private var modelName = ""
    @State private var status = ""
    @State private var request = ""
    @State private var exportPreview = false
    @State private var format = "csv"
    @State private var exportText = ""

    var body: some View {
        let data = filtered
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                PageHeader(title: model.t("Activity", "Статистика"),
                           detail: model.t("Usage observed in the gateway and managed Codex chats.", "Расход, наблюдаемый шлюзом и встроенным Codex.")) {
                    Button { presentExport() } label: { Label(model.t("Export…", "Экспорт…"), systemImage: "square.and.arrow.up") }
                        .buttonStyle(WorkButtonStyle())
                }
                filters
                summary(data)
                usageChart(data)
                cost(data)
                requestList(data)
                SwitchHistory(events: Array(model.workspace.events.prefix(10)))
            }.padding(Theme.pageInset)
        }
        .sheet(isPresented: $exportPreview) { preview.environment(model) }
        .accessibilityIdentifier("activity")
    }

    private var filtered: [UsageSample] {
        let from = Date.now.addingTimeInterval(-Double(range) * 3600)
        return model.workspace.samples.filter { row in
            row.date >= from && (source == "all" || row.source.rawValue == source) &&
                (profile == nil || row.profileID == profile) && (client == nil || row.clientID == client) &&
                (modelName.isEmpty || row.model?.localizedCaseInsensitiveContains(modelName) == true) &&
                (status.isEmpty || row.status == Int(status)) && (request.isEmpty || row.id.uuidString.localizedCaseInsensitiveContains(request))
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker(model.t("Period", "Период"), selection: $range) {
                    Text("1 h").tag(1)
                    Text("24 h").tag(24)
                    Text("7 d").tag(168)
                    Text("30 d").tag(720)
                }.fixedSize()
                Picker(model.t("Source", "Источник"), selection: $source) {
                    Text(model.t("All", "Все")).tag("all")
                    Text(model.t("Gateway", "Шлюз")).tag(UsageSample.Source.gateway.rawValue)
                    Text("App Server").tag(UsageSample.Source.appServer.rawValue)
                }.fixedSize()
                Picker(model.t("Profile", "Профиль"), selection: $profile) {
                    Text(model.t("All", "Все")).tag(nil as UUID?)
                    ForEach(model.workspace.profiles) { Text($0.name).tag(Optional($0.id)) }
                }.lineLimit(1)
            }
            HStack {
                Picker(model.t("Client", "Клиент"), selection: $client) {
                    Text(model.t("All", "Все")).tag(nil as UUID?)
                    ForEach(model.workspace.clients) { Text($0.label).tag(Optional($0.id)) }
                }.fixedSize()
                TextField(model.t("Model", "Модель"), text: $modelName)
                TextField(model.t("HTTP status", "HTTP-статус"), text: $status).frame(idealWidth: 75)
                TextField(model.t("Request ID", "ID запроса"), text: $request)
            }.textFieldStyle(.roundedBorder)
        }
        .controlSize(.small)
        .padding(12)
        .panel()
    }

    private func summary(_ samples: [UsageSample]) -> some View {
        let events = samples.filter { $0.source == .gateway }
        let latency = events.compactMap(\.latencyMs).sorted()
        let input = samples.compactMap(\.input).reduce(0, +)
        let output = samples.compactMap(\.output).reduce(0, +)
        let minute = Date.now.addingTimeInterval(-60)
        let recent = events.filter { $0.date >= minute }
        let tpm = recent.reduce(0) { $0 + ($1.input ?? 0) + ($1.output ?? 0) }
        let errors = events.filter { ($0.status ?? 0) >= 400 }.count
        let stats = [
            (model.t("Input tokens", "Входные токены"), input.formatted()),
            (model.t("Output tokens", "Выходные токены"), output.formatted()),
            ("RPM / TPM · " + model.t("last minute", "последняя минута"), "\(recent.count) / \(tpm)"),
            ("p50 / p95 · ms", percentile(latency, 0.50) + " / " + percentile(latency, 0.95)),
            (model.t("Gateway requests", "Запросы шлюза"), String(events.count)),
            (model.t("HTTP errors", "Ошибки HTTP"), String(errors))
        ]
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: Theme.spacing) {
                ForEach(stats, id: \.0) { item in
                    metric(item).frame(minWidth: 105)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.spacing), count: 3), spacing: Theme.spacing) {
                ForEach(stats, id: \.0) { item in metric(item) }
            }
        }
        .padding(Theme.spacing).panel()
    }

    private func metric(_ item: (String, String)) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.0).font(.caption).foregroundStyle(Theme.muted).lineLimit(2)
            Text(item.1).font(.title3.weight(.medium)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func cost(_ rows: [UsageSample]) -> some View {
        let estimates = rows.compactMap(\.estimatedCost)
        let total = estimates.reduce(0) { $0 + $1.usd }
        let sources = Set(estimates.map { $0.source + " · " + $0.date }).sorted()
        return VStack(alignment: .leading, spacing: 6) {
            SectionTitle(title: model.t("Estimated API spend", "Оценка расходов API"))
            if estimates.isEmpty {
                Text(model.t("No observed request has a price and both token counts.", "Для наблюдаемых запросов пока нет цены и обоих счётчиков токенов."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(total.formatted(.currency(code: "USD").precision(.fractionLength(2...5))))
                    .font(.system(.title3, design: .monospaced))
                Text(model.t("Priced requests", "Запросы с ценой") + " \(estimates.count) / \(rows.filter { $0.source == .gateway }.count)")
                    .font(.caption)
                Text(sources.joined(separator: "  ·  ")).font(.caption2).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(13).panel()
    }

    private func percentile(_ values: [Int], _ fraction: Double) -> String {
        guard !values.isEmpty else { return "—" }
        return String(values[max(0, Int(ceil(Double(values.count) * fraction)) - 1)])
    }

    private func usageChart(_ data: [UsageSample]) -> some View {
        let buckets = Dictionary(grouping: data) { sample in
            Calendar.current.dateInterval(of: range > 24 ? .day : .hour, for: sample.date)?.start ?? sample.date
        }
        let inputTitle = model.t("Input", "Вход")
        let outputTitle = model.t("Output", "Выход")
        return VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: model.t("Observed tokens", "Наблюдаемые токены"))
            Text(model.t("Usage coverage is limited to responses and events received by Switchboard. Aggregated provider reports can have a delay.",
                         "Учтены ответы и события, полученные Switchboard. Агрегированные отчёты провайдера могут поступать с задержкой."))
                .font(.caption).foregroundStyle(.secondary)
            if data.isEmpty {
                Text(model.t("No samples in this period.", "Нет данных за выбранный период.")).font(.callout).foregroundStyle(.secondary)
            } else {
                Chart(buckets.keys.sorted(), id: \.self) { time in
                    let rows = buckets[time] ?? []
                    BarMark(x: .value(model.t("Time", "Время"), time), y: .value(inputTitle, rows.compactMap(\.input).reduce(0, +)))
                        .foregroundStyle(by: .value("Direction", inputTitle))
                    BarMark(x: .value(model.t("Time", "Время"), time), y: .value(outputTitle, rows.compactMap(\.output).reduce(0, +)))
                        .foregroundStyle(by: .value("Direction", outputTitle))
                }
                .chartForegroundStyleScale([inputTitle: Theme.accent, outputTitle: Theme.good])
                .frame(height: 154)
                .accessibilityLabel(model.t("Input and output tokens over time", "Входные и выходные токены по времени"))
                .accessibilityValue(model.t("Samples", "Записей") + " \(data.count) · " + model.t("Time buckets", "Интервалов") + " \(buckets.count)")
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(15).panel()
    }

    private func requestList(_ rows: [UsageSample]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title: model.t("Request events", "События запросов"))
            if rows.isEmpty { Text(model.t("No matching events.", "Подходящих событий нет.")).font(.caption).foregroundStyle(.secondary) }
            ForEach(rows.prefix(16)) { row in
                HStack(spacing: 8) {
                    Text(row.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)
                    Text(row.source == .gateway ? "API" : "App Server")
                    Text(row.model ?? "—").lineLimit(1)
                    Spacer(minLength: 4)
                    Text(row.status.map(String.init) ?? "—")
                    Text(row.latencyMs.map { "\($0) ms" } ?? "—").foregroundStyle(.secondary)
                    Text(row.id.uuidString.prefix(8)).textSelection(.enabled).help(row.id.uuidString)
                }.font(.system(.caption, design: .monospaced))
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(15).panel()
    }

    private var preview: some View {
        SheetLayout(title: model.t("Review diagnostic export", "Проверьте диагностический экспорт"), width: 610) {
            Picker(model.t("Format", "Формат"), selection: $format) {
                Text("CSV").tag("csv")
                Text("JSON").tag("json")
            }.pickerStyle(.segmented)
            TextEditor(text: $exportText).font(.system(.caption, design: .monospaced)).frame(height: 260)
                .accessibilityLabel(model.t("Editable export preview", "Редактируемый предпросмотр экспорта"))
            HStack {
                Button(model.t("Cancel", "Отмена")) { exportPreview = false }
                Spacer()
                Button(model.t("Save reviewed file…", "Сохранить проверенный файл…")) { writeExport() }.buttonStyle(.borderedProminent)
            }
        }
        .onChange(of: format) { _, _ in generate() }
    }

    private func presentExport() {
        generate()
        exportPreview = true
    }

    private func generate() {
        if format == "json" {
            exportText = (try? Codec.encoder(pretty: true).encode(filtered)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        } else { exportText = UsageCSV.render(filtered) }
    }

    private func writeExport() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "switchboard-activity." + format
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try SecureFiles.writeAtomically(Data(exportText.utf8), to: url)
            exportPreview = false
        } catch { model.show(error) }
    }
}
