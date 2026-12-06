import Domain
import SwiftUI

struct ModelRoutingEditor: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    @State private var policy = ModelRouting()
    @State private var pattern = ""
    @State private var candidates = ""
    @State private var mode = ModelRouteRule.Mode.ordered
    @State private var selectedModel = ""
    @State private var priceInput = ""
    @State private var priceOutput = ""
    @State private var priceDate = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
    @State private var priceSource = ""

    var body: some View {
        SheetLayout(title: model.t("Model rules", "Правила моделей") + " · " + profile.name, width: 580) {
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    SectionTitle(title: model.t("Rules in evaluation order", "Правила в порядке проверки"))
                    ForEach(Array(policy.rules.enumerated()), id: \.element.id) { index, rule in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern).font(.system(.callout, design: .monospaced).weight(.medium))
                                Text(rule.candidates.joined(separator: " → ") + (rule.mode == .lowerPrice ? " · USD" : ""))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { policy.rules.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }
                                .disabled(index == 0).accessibilityLabel(model.t("Raise priority", "Повысить приоритет"))
                            Button { policy.rules.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }
                                .disabled(index + 1 >= policy.rules.count).accessibilityLabel(model.t("Lower priority", "Понизить приоритет"))
                            Button(role: .destructive) { policy.rules.remove(at: index) } label: { Image(systemName: "trash") }
                                .accessibilityLabel(model.t("Delete rule", "Удалить правило"))
                        }
                        .controlSize(.small)
                    }
                    TextField(model.t("Exact model or prefix ending with *", "Точное имя или префикс со *"), text: $pattern)
                    TextField(model.t("Candidate models, comma-separated in priority order", "Модели через запятую в порядке приоритета"), text: $candidates)
                    HStack {
                        Picker(model.t("Selection", "Выбор"), selection: $mode) {
                            Text(model.t("Priority order", "По приоритету")).tag(ModelRouteRule.Mode.ordered)
                            Text(model.t("Lowest listed price", "Меньшая указанная цена")).tag(ModelRouteRule.Mode.lowerPrice)
                        }.fixedSize()
                        Spacer()
                        Button(model.t("Add rule", "Добавить правило")) {
                            let value = ModelRouteRule(pattern: pattern.trimmingCharacters(in: .whitespaces), candidates: split(candidates), mode: mode)
                            policy.rules.append(value)
                            pattern = ""
                            candidates = ""
                        }.disabled(pattern.isEmpty || candidates.isEmpty || policy.rules.count >= 50)
                    }
                    Text(model.t("Price rules compare the sum of input and output rates per million tokens.",
                                 "Правила цены сравнивают сумму тарифов входа и выхода за миллион токенов."))
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    modelInformation
                }
                .textFieldStyle(.roundedBorder)
            }.frame(maxHeight: 420)
            HStack {
                Spacer()
                Button(model.t("Save rules", "Сохранить правила")) { save() }.buttonStyle(.borderedProminent)
            }
        }
        .onAppear {
            policy = profile.api?.routing ?? ModelRouting()
            selectedModel = profile.api?.models.first ?? ""
            readPrice()
        }
        .onChange(of: selectedModel) { _, _ in readPrice() }
    }

    private var modelInformation: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionTitle(title: model.t("Capabilities and price", "Возможности и цена"))
            Picker(model.t("Model", "Модель"), selection: $selectedModel) {
                ForEach(profile.api?.models ?? [], id: \.self) { Text($0) }
            }
            if !selectedModel.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), alignment: .leading)]) {
                    ForEach(ModelCapability.allCases, id: \.self) { feature in
                        Toggle(featureName(feature), isOn: Binding(get: { policy.capabilities[selectedModel]?.contains(feature) == true },
                                                                  set: { enabled in
                            if enabled { policy.capabilities[selectedModel, default: []].insert(feature) }
                            else { policy.capabilities[selectedModel]?.remove(feature) }
                        }))
                        .toggleStyle(.checkbox)
                    }
                }
                HStack {
                    TextField(model.t("Input USD / 1M", "Вход USD / 1 млн"), text: $priceInput)
                    TextField(model.t("Output USD / 1M", "Выход USD / 1 млн"), text: $priceOutput)
                    TextField("YYYY-MM-DD", text: $priceDate)
                }
                HStack {
                    TextField(model.t("Price source", "Источник цены"), text: $priceSource)
                    Button(model.t("Set price", "Указать цену")) { setPrice() }.disabled(priceSource.isEmpty)
                    Button(model.t("Clear", "Очистить")) {
                        policy.prices[selectedModel] = nil
                        readPrice()
                    }.disabled(policy.prices[selectedModel] == nil)
                }
                if let price = policy.prices[selectedModel] {
                    Text(price.source + " · " + price.date + " · USD " + price.inputUSDPerMillion.formatted() + " / " + price.outputUSDPerMillion.formatted())
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func featureName(_ capability: ModelCapability) -> String {
        switch capability {
        case .streaming: model.t("Streaming", "Потоковый вывод")
        case .tools: model.t("Tool calls", "Вызовы инструментов")
        case .structuredOutput: model.t("Structured output", "Структурированный вывод")
        case .multimodal: model.t("Multimodal input", "Мультимодальный ввод")
        case .imageGeneration: model.t("Image generation", "Генерация изображений")
        }
    }

    private func readPrice() {
        let price = policy.prices[selectedModel]
        priceInput = price.map { String($0.inputUSDPerMillion) } ?? ""
        priceOutput = price.map { String($0.outputUSDPerMillion) } ?? ""
        priceDate = price?.date ?? Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        priceSource = price?.source ?? ""
    }

    private func setPrice() {
        guard let input = Double(priceInput.replacingOccurrences(of: ",", with: ".")),
              let output = Double(priceOutput.replacingOccurrences(of: ",", with: ".")) else { model.show(Failure.invalidInput); return }
        policy.prices[selectedModel] = ModelPrice(inputUSDPerMillion: input, outputUSDPerMillion: output,
                                                  source: priceSource, date: priceDate)
    }

    private func save() {
        model.perform(profile: profile) {
            try policy.validate(models: profile.api?.models ?? [])
            _ = try await model.call(.apiRouting, ["id": model.id(profile.id), "routing": JSON.encode(policy)])
            model.sheet = nil
        }
    }
}
