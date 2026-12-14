<p align="center">
  <img src="Packaging/AppIcon.png" alt="Codex Switchboard icon" width="116">
</p>

<h1 align="center">Codex Switchboard</h1>

<p align="center">
  <strong>Choose your Codex account. See its quota. Launch from the same workspace.</strong>
</p>

<p align="center">
  Native macOS app · Apple Silicon and Intel · macOS 14+
</p>

<p align="center">
  <a href="https://github.com/rezvvent/codex-tools/releases">Download a release</a> ·
  <a href="#switch-accounts-in-terminal">Switch accounts in Terminal</a> ·
  <a href="#build-from-source">Build from source</a>
</p>

![Codex Switchboard overview with three profiles, separate app and CLI defaults, and upcoming quota resets](docs/overview.png)

Codex Switchboard is a SwiftUI app for developers who work across personal and organization Codex accounts. It brings profile selection, quota windows, reset times, and project folders into one place. Each account signs in through Codex and uses its own `CODEX_HOME`.

| Feature | What you can do |
| --- | --- |
| Live quota view | See remaining quota, window duration, reset times, and the last observed or confirmed reading. |
| Profile switching | Choose independent defaults for built-in Codex, Codex Desktop, and Terminal. |
| Project workspaces | Bind a folder to a profile, launch Codex, and review the chat and its Git changes. |
| Rules | Simulate quota exhaustion and suggest or select a profile for a separate, allowed project. |
| Local API gateway | Issue client keys for approved API projects, route allowed models, and inspect usage. |
| Localization | Use English, Русский, Español, or Deutsch. English is the default. |

## Get started

1. Download the Universal DMG from [GitHub Releases](https://github.com/rezvvent/codex-tools/releases). Open it and drag **Codex Switchboard** to **Applications**.
2. In **Settings → Codex and launch targets**, check the detected Codex executable or choose it manually. The pinned integration tests use Codex CLI **0.174.0**.
3. Choose **Add profile → ChatGPT**, sign in through the browser, then confirm the account and workspace shown in Switchboard. Repeat for each account.
4. Open **Overview** to compare quotas. Choose **Desktop** or **CLI**, then click a profile to open that client. Choose **Built-in** to work in a project chat inside Switchboard.

The downloadable build uses local ad-hoc signing. **Explore offline demo** opens a sample workspace with quota, account, and project scenarios.

```bash
open -na 'dist/Codex Switchboard.app' --args --demo --language es
```

Change the language in **Settings → Appearance and input → Language**. The language changes immediately and persists between launches. **System** follows a supported macOS language preference.

## Open Codex Desktop with a profile

Select **Desktop** in **Overview** and click a connected profile. Switchboard opens the installed OpenAI desktop app with the profile’s Codex home, Keychain login, and a private Desktop data directory. Selecting the profile again focuses its running instance. Each profile has its own Desktop window.

## Switch accounts in Terminal

Select **CLI** in **Overview** and click a connected profile to start Codex in a new terminal session. To use the same default when typing `codex` yourself, connect the zsh integration.

1. Open **Settings → Codex and launch targets → Codex in Terminal** and choose **Connect codex in zsh**.
2. Open a new Terminal window. Switchboard installs a managed zsh hook for the ordinary `codex` command.
3. Run `codex` in Terminal. Switchboard verifies the selected account and starts Codex in its isolated home. The CLI prints the profile and workspace used for the launch.

```bash
codex
codex exec "Summarize this repository"
```

An explicit project binding takes precedence over the CLI default. **Remove zsh integration** removes the managed hook. For a one-off invocation through your original installation, use `command codex`. In other shells, invoke `codex-switchboard run` directly.

## How quota updates work

- **Provider events.** Switchboard watches Codex App Server quota notifications and updates the interface when a new observation is saved. Unreported windows keep their recent values until a later reading. [Codex App Server account events](https://learn.chatgpt.com/docs/app-server)
- **After each turn.** Completing a managed Codex turn schedules a confirmed read. Closely spaced events share a refresh. Notifications and confirmed reads have separate trust levels for quota rules.
- **Background checks.** Selected profiles are checked about once a minute, and other monitored profiles about every three minutes. The owner also checks after a reported reset, waking the Mac, or regaining network access.
- **Local controls.** Use **Refresh** for an immediate check. In **Settings → Background and notifications**, configure monitoring, warning thresholds, quiet hours, and optional launch at login.

A change made by a separate Codex process appears when Codex reports the updated quota or the next check reads it. Switchboard retains the last reading across temporary connection failures.

## Continue an interrupted project task

In **Projects**, choose a reserve account under **Automatic continuation on quota**. To work in Codex CLI, choose **Open in… → CLI** for that folder or use `codex-switchboard run` from the folder. The optional zsh integration also routes `codex` through Switchboard. When Codex CLI records a usage limit for that session, Switchboard opens a new interactive session on the reserve in the same terminal and directory. It restores saved conversation messages and passes along the task, recent findings, plan, command results, and Git status. The original conversation stays in the source account's history. Start the session through Switchboard to enable the automatic handoff.

The same reserve also continues **Built-in Codex** tasks in a new chat when the provider reports a usage limit.

For a manual transfer, open an interrupted task and choose **Continue on another account**. An explicit project binding applies to new chats. Choosing a reserve account also authorizes it to continue tasks in that folder.

## Command-line reference

The app includes a helper at `Contents/Helpers/codex-switchboard`. A source build also places it in `dist/`.

```bash
./dist/codex-switchboard profiles list --json
./dist/codex-switchboard profiles add Work --email user@example.com
./dist/codex-switchboard login Work
./dist/codex-switchboard quota Work
./dist/codex-switchboard use Work
./dist/codex-switchboard run --profile Work -- --help
./dist/codex-switchboard rules test --demo --json
./dist/codex-switchboard doctor
```

Use a profile name or UUID for explicit CLI launches. The helper keeps the terminal attached to Codex and preserves its exit status. Backup imports support a dry run and apply explicitly with `--apply`.

## API gateway

The API gateway is optional. Start it explicitly in the **API gateway** screen or with the CLI. Its default address is `http://127.0.0.1:8427`. Create an API profile with a project key, allow the required models, then issue an independent key to each client.

```bash
./dist/codex-switchboard gateway start --port 8427
./dist/codex-switchboard gateway status --json
./dist/codex-switchboard gateway stop
```

| Adapter | Supported interface |
| --- | --- |
| OpenAI | Responses API and model catalog, with SSE streaming |
| Anthropic | Native Messages requests and streaming |
| Gemini | Native generate-content and streaming requests |

Client policies support model allowlists, key expiry, request limits, active hours, and daily token budgets. Routing rules resolve model aliases and can choose by capabilities or configured prices within an API project. The Activity view reports observed traffic and supports CSV export.

The separate `switchboard-gateway` executable runs headlessly on macOS and Linux. It uses private key files and can optionally persist client state and usage budgets.

```bash
scripts/swift build --product switchboard-gateway
.build/debug/switchboard-gateway check --config /absolute/path/config.json
.build/debug/switchboard-gateway serve --config /absolute/path/config.json
docker build -t switchboard-gateway:local .
```

The example binds to loopback. A non-loopback listener requires TLS, an IP allowlist, and a client key. The management API uses its own key. [Headless configuration example](Packaging/gateway.example.json)

## Data and session boundaries

- **Account isolation.** Codex uses an independent home and its Keychain integration for each profile. Switchboard stores its API credentials and local client keys in the macOS Keychain.
- **Project affinity.** Chats retain their account, workspace, and folder. A rule can choose a profile for future separate work when a fresh provider-confirmed reading supports the decision.
- **Local metadata.** SQLite stores profile metadata, selections, quota observations, and usage in `~/Library/Application Support/Codex Switchboard`. A local owner process coordinates the app and CLI over a same-user Unix socket.
- **Portable backups.** Export includes profile metadata, projects, selections, and settings. Restored profiles sign in again.

## Build from source

The Swift toolchain is pinned to **6.3.3** in `.swift-version`. SwiftPM dependencies are pinned in `Package.resolved`. Use a macOS SDK and Command Line Tools or Xcode. `scripts/bootstrap-toolchain` can prepare the pinned Swift toolchain locally when the system version differs.

```bash
git clone https://github.com/rezvvent/codex-tools.git
cd codex-tools
scripts/swift package resolve
scripts/swift test --disable-automatic-resolution --jobs 3
scripts/package-macos --with-gateway
```

| Output | Location |
| --- | --- |
| Universal app bundle | `dist/Codex Switchboard.app` |
| Universal disk image and SHA-256 | `dist/Codex-Switchboard-<version>-universal.dmg` and `.dmg.sha256` |
| CLI and headless gateway | `dist/codex-switchboard` and `dist/switchboard-gateway` |

For Xcode, open `CodexSwitchboard.xcodeproj` and choose the **CodexSwitchboard** scheme. The macOS workflow tests SwiftPM, packaging, gateway streaming, and the offline interface with XCUITest. [macOS workflow](.github/workflows/macos.yml)

`scripts/generate-icon` regenerates the packaged `.icns` from the PNG master. For a Developer ID distribution, `scripts/package-macos --distribution --with-gateway` uses the supplied signing identity and stored notarytool profile. [Apple distribution and notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
