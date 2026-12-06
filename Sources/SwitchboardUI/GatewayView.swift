import AppKit
import CodexRuntime
import Domain
import Gateway
import Storage
import SwiftUI

struct GatewayView: View {
    @Environment(AppModel.self) private var model
    @State private var changing = false
    @State private var port = ""
    @State private var proposedPort: Int?
    @State private var retiring: GatewayClient?
    @State private var checking: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                PageHeader(title: model.t("API gateway", "API-шлюз"), detail: model.t("Official API requests from approved clients.", "Запросы к официальным API от разрешённых клиентов.")) {
                    Button(model.t("Integration setup", "Мастера интеграций")) { model.sheet = .integrations }
                        .buttonStyle(WorkButtonStyle())
                }
                listener
                profiles
                clients
            }.padding(Theme.pageInset)
        }
        .onAppear { port = String(model.workspace.settings.port) }
        .confirmationDialog(model.t("Revoke this client’s key?", "Отозвать ключ клиента?"),
                            isPresented: Binding(get: { retiring != nil }, set: { if !$0 { retiring = nil } })) {
            if let client = retiring {
                Button(model.t("Revoke key", "Отозвать ключ"), role: .destructive) {
                    retiring = nil
                    model.perform { _ = try await model.call(.clientRemove, ["id": model.id(client.id)]) }
                }
            }
        }
        .accessibilityIdentifier("gateway")
    }

    private var listener: some View {
        let gateway = model.status?.gateway
        let actual = gateway?.port
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                Image(systemName: actual == nil ? "bolt.slash.circle" : "bolt.horizontal.circle.fill")
                    .font(.title2).foregroundStyle(actual == nil ? .secondary : Theme.good)
                VStack(alignment: .leading, spacing: 4) {
                    SectionTitle(title: actual == nil ? model.t("Gateway stopped", "Шлюз остановлен") :
                                    model.t("Listening on loopback", "Слушает loopback"))
                    if let actual {
                        Text("http://127.0.0.1:\(actual)/v1")
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary)
                    } else {
                        Text(model.t("Profile management runs with no HTTP listener.", "Управление профилями работает без HTTP-сервера."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(actual == nil ? model.t("Start gateway", "Запустить шлюз") : model.t("Stop gateway", "Остановить шлюз")) {
                    change(actual != nil)
                }
                .buttonStyle(WorkButtonStyle(kind: .primary))
                .disabled(changing || model.demo != nil)
            }
            HStack {
                Text(model.t("Port", "Порт")).font(.caption)
                TextField("8427", text: $port).textFieldStyle(.roundedBorder).frame(width: 70).monospacedDigit()
                    .disabled(actual != nil)
                Button(model.t("Save port", "Сохранить порт")) {
                    guard let number = Int(port) else { model.show(Failure.invalidInput); return }
                    var configuration = model.workspace.settings
                    configuration.port = number
                    model.save(configuration)
                }.disabled(actual != nil || Int(port) == model.workspace.settings.port || model.demo != nil)
                if let proposedPort {
                    Button(model.t("Try port ", "Попробовать порт ") + String(proposedPort)) {
                        port = String(proposedPort)
                        self.proposedPort = nil
                        change(false)
                    }
                }
                Spacer()
            }.controlSize(.small)
            if let gateway, actual != nil {
                StatusMark(title: model.t("Clients", "Клиенты") + " \(gateway.authorizedClients) · " +
                                model.t("In flight", "В работе") + " \(gateway.active) · " +
                                model.t("Served", "Обработано") + " \(gateway.completed)", symbol: "chart.bar", tone: .secondary)
            }
        }
        .padding(Theme.spacing)
        .panel()
    }

    private var profiles: some View {
        let profiles = model.visibleProfiles.filter { $0.api != nil }
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                SectionTitle(title: model.t("API projects and models", "Проекты и модели API"))
                Spacer()
                Button(model.t("Add API profile", "Добавить профиль API")) { model.sheet = .add }
            }
            if profiles.isEmpty {
                Text(model.t("Connect an OpenAI API project or an approved organization provider.", "Подключите проект OpenAI API или утверждённого провайдера организации."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(profiles) { profile in
                VStack(alignment: .leading, spacing: 6) {
                    Divider()
                    HStack {
                        Avatar(profile: profile, size: 31)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name).font(.callout.weight(.semibold))
                            Text(profile.api?.endpoint.absoluteString ?? "").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(model.t("Test connection", "Проверить связь")) { test(profile) }
                            .disabled(!profile.eligibleForWork || checking != nil || model.demo != nil)
                        Button(model.t("Configure", "Настроить")) { model.sheet = .api(profile.id) }
                    }
                    Text((profile.api?.models ?? []).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    if let observation = model.status?.gateway.observations[profile.id] {
                        let values = [observation.requestsPerMinuteLimit.map { "RPM \($0)" },
                                      observation.tokensPerMinuteLimit.map { "TPM \($0)" }].compactMap { $0 }
                        if !values.isEmpty {
                            Text(model.t("Observed response headers", "Наблюдаемые заголовки") + " · " +
                                 values.joined(separator: " · ") + " · " + observation.observedAt.formatted(date: .omitted, time: .shortened))
                                .font(.caption2).monospacedDigit()
                        }
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(15).panel()
    }

    private var clients: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                SectionTitle(title: model.t("Client access", "Доступ клиентов"))
                Spacer()
                Button(model.t("Issue access key", "Выпустить ключ")) { model.sheet = .client }
                    .disabled(model.demo != nil || !model.visibleProfiles.contains { $0.api != nil && $0.eligibleForWork })
            }
            if model.workspace.clients.isEmpty {
                Text(model.t("No local client keys issued.", "Локальные ключи ещё не выпущены.")).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.workspace.clients) { client in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(client.label).font(.callout.weight(.semibold))
                        Text([model.workspace.profiles.first(where: { $0.id == client.profileID })?.name,
                              "\(client.rpm) RPM", client.expiresAt?.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(model.t("Enabled", "Включён"), isOn: Binding(get: { client.enabled }, set: { active in
                        var updated = client
                        updated.enabled = active
                        model.perform { _ = try await model.call(.clientUpdate, payload: JSON.encode(updated)) }
                    }))
                    Menu(model.t("Key settings", "Настройки ключа")) {
                        Button(model.t("Edit access", "Изменить доступ")) { model.sheet = .clientEdit(client.id) }
                        Button(model.t("Rotate key…", "Перевыпустить ключ…")) { model.sheet = .rotateKey(client.id) }
                        Button(model.t("Revoke…", "Отозвать…"), role: .destructive) { retiring = client }
                    }.fixedSize()
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(15).panel()
    }

    private func test(_ profile: Profile) {
        checking = profile.id
        model.perform(profile: profile) {
            defer { checking = nil }
            _ = try await model.call(.gatewayProbe, ["id": model.id(profile.id)])
            model.message = model.t("Model catalog received from the configured endpoint.", "Каталог моделей получен с настроенного адреса.")
        }
    }

    private func change(_ wasRunning: Bool) {
        changing = true
        model.perform {
            defer { changing = false }
            if wasRunning { _ = try await model.call(.gatewayStop); return }
            guard let port = Int(port) else { throw Failure.invalidInput }
            do { _ = try await model.call(.gatewayStart, ["port": .integer(Int64(port))]) }
            catch Failure.conflict {
                proposedPort = try await model.call(.gatewayFreePort).int
                model.issue = model.t("That port could not be bound. Choose a free port.", "Порт недоступен. Выберите свободный порт.")
            }
        }
    }
}

struct ClientSheet: View {
    @Environment(AppModel.self) private var model
    let existing: GatewayClient?
    @State private var profileID: UUID?
    @State private var label = ""
    @State private var selected = Set<String>()
    @State private var rpm = 30
    @State private var expiring = true
    @State private var expiry = Date().addingTimeInterval(30 * 86400)
    @State private var budget = ""
    @State private var hours = ""
    @State private var issued = ""
    @State private var saving = false

    private var profiles: [Profile] { model.visibleProfiles.filter { $0.api != nil && $0.eligibleForWork } }

    var body: some View {
        SheetLayout(title: model.t("Client access key", "Ключ доступа клиента")) {
            if issued.isEmpty {
                TextField(model.t("Client name", "Имя клиента"), text: $label).textFieldStyle(.roundedBorder)
                Picker(model.t("Upstream project", "Проект провайдера"), selection: $profileID) {
                    ForEach(profiles) { Text($0.name + " · " + ($0.api?.project ?? model.billing($0.kind))).tag(Optional($0.id)) }
                }.disabled(existing != nil)
                if let api = profiles.first(where: { $0.id == profileID })?.api {
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(api.models, id: \.self) { name in
                                Toggle(name, isOn: Binding(get: { selected.contains(name) }, set: {
                                    if $0 { selected.insert(name) } else { selected.remove(name) }
                                })).toggleStyle(.checkbox)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: min(105, CGFloat(max(1, api.models.count) * 23)))
                }
                HStack {
                    Stepper("\(rpm) RPM", value: $rpm, in: 1...3000)
                    Toggle(model.t("Expires", "Истекает"), isOn: $expiring)
                    if expiring { DatePicker("", selection: $expiry, in: Date()..., displayedComponents: .date).labelsHidden() }
                }
                TextField(model.t("Daily token budget (optional)", "Суточный бюджет токенов (необязательно)"), text: $budget)
                TextField(model.t("Active hours (0–23, comma-separated)", "Разрешённые часы (0–23 через запятую)"), text: $hours)
                Button(existing == nil ? model.t("Issue key", "Выпустить ключ") : model.t("Save access", "Сохранить доступ")) { issue() }
                    .buttonStyle(.borderedProminent).disabled(saving || profileID == nil || selected.isEmpty || label.isEmpty)
            } else { IssuedKeyView(key: issued) }
        }
        .onAppear {
            profileID = existing?.profileID ?? profiles.first?.id
            if let existing {
                label = existing.label
                selected = Set(existing.models)
                rpm = existing.rpm
                expiring = existing.expiresAt != nil
                expiry = existing.expiresAt ?? expiry
                budget = existing.dailyTokenBudget.map(String.init) ?? ""
                hours = existing.activeHours?.map(String.init).joined(separator: ", ") ?? ""
            }
        }
        .onChange(of: profileID) { _, _ in if existing == nil { selected.removeAll() } }
    }

    private func issue() {
        guard let profileID else { return }
        let hours = split(hours)
        let parsed = hours.compactMap(Int.init)
        guard hours.count == parsed.count, budget.isEmpty || Int(budget) != nil else { model.show(Failure.invalidInput); return }
        var client = existing ?? GatewayClient(label: label, profileID: profileID, models: selected.sorted())
        client.label = label
        client.models = selected.sorted()
        client.rpm = rpm
        client.expiresAt = expiring ? expiry : nil
        client.activeHours = parsed.isEmpty ? nil : parsed
        client.dailyTokenBudget = Int(budget)
        saving = true
        model.perform {
            defer { saving = false }
            if existing == nil {
                issued = try await model.call(.clientAdd, payload: JSON.encode(client)).string ?? ""
            } else {
                _ = try await model.call(.clientUpdate, payload: JSON.encode(client))
                model.sheet = nil
            }
        }
    }
}

struct RotateKeySheet: View {
    @Environment(AppModel.self) private var model
    let client: GatewayClient
    @State private var key = ""
    @State private var working = false

    var body: some View {
        SheetLayout(title: model.t("Rotate client key", "Перевыпустить ключ") + " · " + client.label) {
            if key.isEmpty {
                Text(model.t("Replace the client’s stored credential after rotating it. The current credential stops working immediately.",
                             "После перевыпуска обновите ключ в клиенте. Текущий ключ сразу перестанет действовать."))
                    .foregroundStyle(.secondary)
                Button(model.t("Rotate and show key", "Перевыпустить и показать ключ")) {
                    working = true
                    model.perform {
                        defer { working = false }
                        guard let received = try await model.call(.clientRotate, ["id": model.id(client.id)]).string
                        else { throw Failure.transport }
                        key = received
                    }
                }.buttonStyle(.borderedProminent).disabled(working)
            } else { IssuedKeyView(key: key) }
        }
    }
}

private struct IssuedKeyView: View {
    @Environment(AppModel.self) private var model
    let key: String

    var body: some View {
        Label(model.t("Save this key in the client’s credential store.", "Сохраните ключ в хранилище клиента."), systemImage: "key")
        Text(key).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
        HStack {
            Button(model.t("Copy key", "Скопировать ключ")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(key, forType: .string)
            }
            Button(model.t("Done", "Готово")) { model.sheet = nil }.buttonStyle(.borderedProminent)
        }
    }
}

struct IntegrationSheet: View {
    @Environment(AppModel.self) private var model
    @State private var client = "Codex"
    @State private var status = ""
    @State private var versionDetected = false
    @State private var profileID: UUID?
    @State private var modelName = ""
    @State private var key = ""
    @State private var connectivity = ""

    private var profiles: [Profile] { model.visibleProfiles.filter { $0.api != nil } }
    private var chosen: Profile? { profiles.first { $0.id == profileID } }
    private var origin: String { "http://127.0.0.1:" + String(model.status?.gateway.port ?? model.workspace.settings.port) }
    private var base: String { client == "Claude Code" ? origin : origin + "/v1" }

    var body: some View {
        SheetLayout(title: model.t("Integration setup", "Мастера интеграций"), width: 580) {
            HStack {
                Picker(model.t("Client", "Клиент"), selection: $client) {
                    ForEach(["Codex", "OpenCode", "Claude Code", "Cherry Studio", "Kilo Code", "OpenAI SDK"], id: \.self) { Text($0) }
                }
                Button(model.t("Check installed version", "Проверить установленную версию")) { detect() }
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Picker(model.t("API profile", "Профиль API"), selection: $profileID) {
                    Text("—").tag(UUID?.none)
                    ForEach(profiles) { Text($0.name).tag(Optional($0.id)) }
                }
                Picker(model.t("Model", "Модель"), selection: $modelName) {
                    Text("—").tag("")
                    ForEach(chosen?.api?.models ?? [], id: \.self) { Text($0) }
                }
            }
            LabeledContent("Base URL", value: base).font(.caption).textSelection(.enabled)
            if let adapter = chosen?.api?.adapter, (client == "Claude Code" && adapter != .anthropic) ||
                (client != "Claude Code" && adapter != .openAI) {
                Text(model.t("Choose a profile for the client’s native API.", "Выберите профиль с нативным протоколом клиента."))
                    .foregroundStyle(Theme.warning).font(.caption)
            }
            ScrollView {
                Text(snippet)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .frame(height: 148)
            .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
            HStack {
                Button(model.t("Export preview…", "Экспортировать пример…")) { export() }
                Link(model.t("Client documentation", "Документация клиента"), destination: documentation)
            }
            if let fileIntegration {
                IntegrationFileControls(integration: fileIntegration, versionDetected: versionDetected,
                                        port: model.status?.gateway.port ?? model.workspace.settings.port, modelName: modelName)
                    .id(client + modelName)
            }
            HStack {
                SecureField(model.t("Local client key", "Локальный ключ клиента"), text: $key)
                Button(model.t("Test model catalog", "Проверить каталог")) { test() }
                    .disabled(key.isEmpty || model.status?.gateway.port == nil)
            }
            if !connectivity.isEmpty { Text(connectivity).font(.caption) }
        }
        .onAppear { profileID = profiles.first?.id }
        .onChange(of: profileID) { _, _ in modelName = chosen?.api?.models.first ?? "" }
        .onChange(of: client) { _, _ in
            status = ""
            connectivity = ""
            versionDetected = false
        }
    }

    private var fileIntegration: FileIntegration? {
        switch (client, chosen?.api?.adapter) {
        case ("Codex", .openAI): .codex
        case ("OpenCode", .openAI): .openCode
        case ("Claude Code", .anthropic): .claude
        default: nil
        }
    }

    private var snippet: String {
        let name = modelName.isEmpty ? "YOUR_ALLOWED_MODEL" : modelName
        switch client {
        case "Codex":
            return """
                model_provider = "switchboard"
                model = "\(name)"

                [model_providers.switchboard]
                name = "Codex Switchboard"
                base_url = "\(base)"
                wire_api = "responses"
                env_key = "SWITCHBOARD_API_KEY"
                """
        case "OpenCode":
            return """
                {
                  "provider": { "switchboard": {
                    "npm": "@ai-sdk/openai-compatible",
                    "options": { "baseURL": "\(base)", "apiKey": "{env:SWITCHBOARD_API_KEY}" },
                    "models": { "\(name)": { "name": "\(name)" } }
                  } }
                }
                """
        case "Claude Code":
            return """
                ANTHROPIC_BASE_URL=\(base)
                ANTHROPIC_AUTH_TOKEN=<local-key>
                ANTHROPIC_MODEL=\(name)
                """
        case "OpenAI SDK":
            return """
                import os
                from openai import OpenAI
                api = OpenAI(base_url="\(base)", api_key=os.environ["SWITCHBOARD_API_KEY"])
                reply = api.responses.create(model="\(name)", input="Hello")
                """
        default:
            return """
                Provider: OpenAI Compatible
                Base URL: \(base)
                API key: <local-key>
                Model: \(name)
                """
        }
    }

    private var documentation: URL {
        let links = [
            "Codex": "https://learn.chatgpt.com/docs/config-file/config-reference",
            "OpenCode": "https://opencode.ai/docs/providers/",
            "Claude Code": "https://code.claude.com/docs/en/llm-gateway",
            "Cherry Studio": "https://docs.cherry-ai.com/en-us",
            "Kilo Code": "https://kilo.ai/docs/ai-providers/openai-compatible",
            "OpenAI SDK": "https://developers.openai.com/api/docs/quickstart"
        ]
        return URL(string: links[client] ?? links["Codex"]!)!
    }

    private func detect() {
        let current = client
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        Task {
            let detected: String?
            switch current {
            case "Codex": detected = try? await RuntimeDiscovery.locate(explicit: model.workspace.settings.executable).version
            case "OpenCode":
                detected = try? await Command.capture(home + "/.opencode/bin/opencode", ["--version"], timeout: 4)
            case "Claude Code":
                var paths = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
                let nvm = URL(fileURLWithPath: home + "/.nvm/versions/node")
                if let versions = try? FileManager.default.contentsOfDirectory(at: nvm, includingPropertiesForKeys: nil) {
                    paths += versions.map { $0.appendingPathComponent("bin/claude").path }
                }
                if let binary = paths.first(where: FileManager.default.isExecutableFile(atPath:)) {
                    detected = try? await Command.capture(binary, ["--version"], timeout: 5)
                } else { detected = nil }
            case "Cherry Studio":
                detected = Bundle(path: "/Applications/Cherry Studio.app")?.infoDictionary?["CFBundleShortVersionString"] as? String
            case "Kilo Code":
                let root = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode")
                if let path = root?.appendingPathComponent("Contents/Resources/app/bin/code").path {
                    let extensions = try? await Command.capture(path, ["--list-extensions", "--show-versions"], timeout: 7)
                    detected = extensions?.split(whereSeparator: \.isNewline).first(where: {
                        $0.lowercased().hasPrefix("kilocode.kilo-code@")
                    }).map(String.init)
                } else { detected = nil }
            case "OpenAI SDK":
                detected = try? await Command.capture("/usr/bin/python3", ["-c", "from importlib.metadata import version; print(version('openai'))"], timeout: 5)
            default: detected = nil
            }
            guard client == current else { return }
            versionDetected = detected?.contains(where: \.isNumber) == true &&
                (current != "Codex" || detected?.hasPrefix("codex-cli 0.174.0") == true)
            status = detected.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)) } ??
                model.t("Version could not be verified. Use the manual setup below.", "Версия не подтверждена. Используйте ручную настройку ниже.")
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "switchboard-" + client.lowercased().replacingOccurrences(of: " ", with: "-") + "-example.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try SecureFiles.writeAtomically(Data(snippet.utf8), to: url) }
        catch { model.show(error) }
    }

    private func test() {
        let candidate = key
        key = ""
        Task {
            guard let url = URL(string: origin + "/v1/models") else { return }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.addValue("Bearer " + candidate, forHTTPHeaderField: "Authorization")
            let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.authentication }
                let value = try Codec.decoder().decode(JSON.self, from: data)
                connectivity = model.t("Catalog received", "Каталог получен") + " · " + String(value["data"].array?.count ?? 0)
            } catch { model.show(error) }
        }
    }
}

struct IntegrationFileControls: View {
    @Environment(AppModel.self) private var model
    let integration: FileIntegration
    let versionDetected: Bool
    let port: Int
    let modelName: String
    @State private var patch: ConfigurationPatch?
    @State private var receipt: ConfigurationPatch.Receipt?
    @State private var result = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button(model.t("Preview file change…", "Предпросмотр изменения файла…")) { stage() }
                    .disabled(!versionDetected || modelName.isEmpty || model.demo != nil || receipt != nil)
                if receipt != nil {
                    Button(model.t("Undo applied entry", "Отменить внесённую запись")) { undo() }
                }
            }
            if let patch {
                Text(patch.receipt.file).font(.caption).lineLimit(1).truncationMode(.middle)
                ScrollView {
                    Text(patch.preview).font(.system(.caption2, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(height: 76)
                Button(model.t("Apply previewed entry", "Применить показанную запись")) { apply(patch) }
                    .buttonStyle(.borderedProminent)
            }
            if !result.isEmpty { Text(result).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { loadReceipt() }
    }

    private func receiptFile() throws -> URL {
        let directory = try SecureFiles.directory(WorkspacePaths().root.appendingPathComponent("IntegrationChanges", isDirectory: true))
        return directory.appendingPathComponent(integration.rawValue + ".json")
    }

    private func loadReceipt() {
        guard model.demo == nil else { return }
        if let file = try? receiptFile(), let bytes = try? SecureFiles.read(file) {
            receipt = try? Codec.decoder().decode(ConfigurationPatch.Receipt.self, from: bytes)
        }
    }

    private func stage() {
        let panel = NSOpenPanel()
        panel.prompt = model.t("Preview", "Предпросмотр")
        panel.message = integration.filenames.joined(separator: " / ")
        guard panel.runModal() == .OK, let chosen = panel.url,
              let path = SecureFiles.canonicalPath(chosen.path), chosen.lastPathComponent == URL(fileURLWithPath: path).lastPathComponent else { return }
        do {
            patch = try ConfigurationPatch(integration: integration, path: URL(fileURLWithPath: path), port: port, model: modelName)
            result = ""
        } catch { model.show(error) }
    }

    private func apply(_ value: ConfigurationPatch) {
        do {
            let file = try receiptFile()
            try SecureFiles.writeAtomically(Codec.encoder().encode(value.receipt), to: file)
            do { try value.apply() }
            catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
            receipt = value.receipt
            patch = nil
            let detail = integration == .codex ?
                model.t("Select the switchboard provider in Codex and supply SWITCHBOARD_API_KEY.", "Выберите провайдер switchboard в Codex и передайте SWITCHBOARD_API_KEY.") :
                model.t("Supply the local key using the integration instructions.", "Передайте локальный ключ по инструкции для клиента.")
            result = model.t("Entry applied. ", "Запись внесена. ") + detail
        } catch { model.show(error) }
    }

    private func undo() {
        guard let receipt else { return }
        do {
            try receipt.revert()
            try? FileManager.default.removeItem(at: receiptFile())
            self.receipt = nil
            result = model.t("The added entry was removed.", "Добавленная запись удалена.")
        } catch { model.show(error) }
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                               newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
