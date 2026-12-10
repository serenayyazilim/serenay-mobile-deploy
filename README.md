<p align="center">
  <img src=".github/banner.png" alt="Serenay Mobile Deploy" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/serenayyazilim/serenay-mobile-deploy/releases/latest"><img src="https://img.shields.io/github/v/release/serenayyazilim/serenay-mobile-deploy?label=release" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/serenayyazilim/serenay-mobile-deploy" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-macOS-000000?logo=apple&logoColor=white" alt="Platform">
  <a href="https://github.com/serenayyazilim/homebrew-serenay-mobile-deploy"><img src="https://img.shields.io/badge/homebrew-available-fbb040?logo=homebrew&logoColor=white" alt="Homebrew"></a>
</p>

# Serenay Mobile Deploy

A desktop app for running and deploying mobile apps — Flutter, React Native, Expo, native iOS (Swift) and native Android (Kotlin) — to the App Store, Google Play, and AppGallery.

## Features

- **Any mobile project** — Flutter, React Native, Expo, native iOS and native Android projects are detected automatically; each can be run on a simulator/device and deployed from the same panel.
- **Project setup wizard** — prepares a project for deploy on first open: runs `expo prebuild` for Expo apps, generates the fastlane `Fastfile`/`Appfile` (or adds only the missing lanes to an existing setup), and checks store readiness (App Store Connect key, Team ID, Play service account, Android release signing, whether the app exists in each store).
- **Multi-platform deploy from a single panel** — manage iOS (App Store Connect), Android (Google Play), and Huawei (AppGallery) build/upload flows from one interface.
- **Fastlane integration** — a Ruby-based deploy script reads and uses the project's `fastlane` metadata (store descriptions, locales).
- **Optional smoke test gate** — tick "Smoke and Maestro tests" in the deploy dialog (or pass `smoke_test` to the MCP `deploy` tool) and, if the project has `smoke/android.sh` or `smoke/ios.sh`, deploy runs it after the build and before the upload; a non-zero exit stops the deploy. Off by default.
- **Disk space cleanup** — when less than 20 GB is free (`MIN_FREE_GB` changes it), deploy first deletes Xcode DerivedData, Xcode archives older than 30 days, and the Gradle caches and wrappers of Gradle versions other than the project's.
- **Rejected build detection** — when Apple rejects an uploaded iOS build (e.g. ITMS-90683, reported only by email), the build never shows up in App Store Connect and fastlane would wait forever; the deploy stops after 30 minutes of waiting for it (`BUILD_WAIT_MINUTES` changes it) and says to check the email.
- **App Store Connect management** — API key authentication, a dedicated screen to browse/search all your ASC apps, creating/editing/submitting In-App Events, uploading localizations and screenshots, listing territories.
- **Per-store versions** — Google Play and App Store versions are synced (also from MCP with `sync_store_versions`) and shown separately when they differ (version tab, sync result, MCP `list_projects`).
- **Version sync** — aligns the version/build number across `pubspec.yaml` (Flutter), `app.json` (Expo) and the iOS and Android project files with a single command.
- **Multi-project / workspace support** — automatically detects and manages either multiple apps in one workspace (`sermobileboss` mode) or a single project (`generic` mode).
- **Firebase integration** — Firebase account management and project creation.
- **Sentry integration** — release/project creation and auth check (via `~/.sentryclirc` or an environment variable).
- **Slack notifications** — reports deploy success/failure to a Slack channel via webhook.
- **Store localizations** — fetches locale-specific store descriptions from fastlane metadata directories.
- **Multi-language UI** — English and Turkish, switchable in-app.

## Platform support

| Platform | Architecture           | Status                                                                     |
|----------|------------------------|-----------------------------------------------------------------------------|
| macOS    | Apple Silicon (arm64)  | ✅ [Homebrew](https://github.com/serenayyazilim/homebrew-serenay-mobile-deploy) / [direct download](https://github.com/serenayyazilim/serenay-mobile-deploy/releases/latest) |
| macOS    | Intel (x86_64)         | 🚧 Planned                                                                 |
| Windows  | x86_64                 | 🚧 Planned                                                                 |
| Linux    | x86_64                 | 🚧 Planned                                                                 |

## Installation

### Homebrew (macOS, Apple Silicon)

```bash
brew tap serenayyazilim/serenay-mobile-deploy
brew install --cask serenay-mobile-deploy
```

To update to the latest version later:

```bash
brew upgrade --cask serenay-mobile-deploy
```

### First launch

This build isn't signed with a paid Apple Developer ID, so macOS Gatekeeper blocks it as coming from an "unidentified developer" the first time you open it. Either:

- Right-click (or Control-click) the app in Finder/Launchpad and choose **Open**, then confirm in the dialog that appears, **or**
- Remove the quarantine flag from the terminal:

  ```bash
  xattr -dr com.apple.quarantine "/Applications/Serenay Mobile Deploy.app"
  ```

You only need to do this once per install.

## Tech stack

| Layer      | Technology                          |
|------------|---------------------------------------|
| UI         | SvelteKit 5, TypeScript, Tailwind CSS |
| Desktop    | Tauri 2 (Rust)                        |
| Deploy     | Ruby (Fastlane scripts)               |

## Requirements

To build/develop this app:

- [Node.js](https://nodejs.org) 18+
- [Rust](https://www.rust-lang.org/tools/install) (stable) + Tauri system dependencies — see [Tauri Prerequisites](https://tauri.app/start/prerequisites/)
- [Ruby](https://www.ruby-lang.org) (for the deploy scripts)

To run/build/deploy a project *through* this app (the app shells out to these tools on your `PATH`; it does not bundle or install them):

- **All projects:** [Fastlane](https://fastlane.tools), Xcode (iOS) and/or Android SDK (Android). The device list comes from `flutter devices`, so the [Flutter SDK](https://flutter.dev/docs/get-started/install) is needed for Build & Run on any project.
- **Flutter:** `flutter`/`dart`. Dependencies (`flutter pub get`) and FlutterFire configuration are handled automatically on each run.
- **React Native / Expo:** [Node.js](https://nodejs.org) with the project's dependencies installed (`npm install`). Runs use `react-native run-ios`/`run-android` or `expo run:ios`/`run:android`; Expo projects are prebuilt by the setup wizard.
- **Native iOS / Android:** nothing extra — the generated fastlane lanes build the app.

## Configuration

App Store Connect credentials (Issuer ID, Key ID, `.p8` private key) and the Slack webhook URL are entered in-app, via **Settings**, per workspace — stored only in that workspace's directory, never sent to the repo or anywhere else. Slack: **Settings > Slack**, paste an [incoming webhook URL](https://api.slack.com/messaging/webhooks), save, and optionally send a test message.

The following integrations are optional and enabled via environment variables instead:

| Variable              | Description                                      |
|------------------------|--------------------------------------------------|
| `SLACK_WEBHOOK_URL`   | Slack webhook URL, used as a fallback when nothing is set in Settings |
| `SENTRY_AUTH_TOKEN`   | Sentry API token (falls back to reading `~/.sentryclirc`) |
| `SENTRY_ORG`          | Sentry organization slug                          |

## AI control (MCP)

While the app is open with a workspace, it serves an MCP server on `http://127.0.0.1:47321/mcp` (every request needs a token, see below). Add it to Claude Code once, with a token from `mcp-tokens.json`:

```sh
claude mcp add --transport http --scope user serenay-deploy http://127.0.0.1:47321/mcp --header "Authorization: Bearer <token>"
```

Then ask in plain words, e.g. *"deploy sellerapp to TestFlight with the notes: login fixes"*, *"run it on the iPhone simulator"* or *"make the primary color red"*. The tools:

| Area | Tools |
|------|-------|
| Workspace | `status`, `logs`, `list_workspaces`, `open_workspace`, `list_projects`, `store_installs`, `deploy_history`, `git_status`, `git_switch` |
| Deploy, run, test | `deploy`, `list_devices`, `run_app`, `hot_reload`, `hot_restart`, `stop_app`, `run_tests`, `test_screenshots`, `maestro_flows`, `maestro_flow_write`, `remote_access` |
| Version and settings | `set_version`, `rename_project`, `get_project_config`, `update_project_config`, `get_colors`, `update_colors`, `get_splash_color`, `set_splash_color`, `set_project_asset`, `check_splash_image`, `create_project` |
| Store setup | `setup_readiness`, `setup_apply`, `complete_fastlane`, `set_team_id`, `set_play_key`, `store_check`, `store_locales`, `build_aab` |
| App Store Connect | `asc_status`, `asc_apps`, `asc_territories`, `asc_events_list`, `asc_event_get`/`create`/`update`/`delete`/`submit`, `asc_localization_create`/`update`/`delete`, `asc_screenshots`, `asc_screenshot_upload`/`delete` |
| Integrations | `firebase_accounts`, `firebase_create_project`, `sentry_check`, `sentry_create_project`, `slack_test` |

**Tokens and permissions:** the tokens live in `~/Library/Application Support/com.serenaymobiledeploy.app/mcp-tokens.json`, one entry per person or device, each with the permissions switched on for it. The file is read on every request, so adding or removing a permission applies at once, without a restart.

| Permission | Allows |
|------------|--------|
| `read` | `status`, `logs`, `list_projects`, `store_installs`, `deploy_history`, `list_devices`, `git_status`, `get_*`, `store_check`, `store_locales`, `setup_readiness`, `test_screenshots`, `maestro_flows`, and the `asc_*` reads |
| `run` | `run_app`, `sim_link`, `hot_reload`, `hot_restart`, `stop_app`, `run_tests`, `maestro_flow_write`, `remote_access`, `slack_test` |
| `deploy` | `deploy`, `stop_deploy`, `sync_store_versions`, `build_aab`, `complete_fastlane` |
| `store` | `asc_event_*`, `asc_localization_*`, `asc_screenshot_upload`/`delete` (changes to the store listings) |
| `project` | `set_version`, `rename_project`, `update_project_config`, `update_colors`, `set_splash_color`, `set_project_asset`, `create_project`, `setup_apply`, `set_team_id`, `set_play_key` |
| `system` | `open_workspace`, `git_switch`, `app_check_update`, `app_update`, `firebase_create_project`, `sentry_create_project` |

```json
[
  { "name": "default", "token": "…", "permissions": ["read", "run", "deploy", "store", "project", "system"] },
  { "name": "qa-phone", "token": "…", "permissions": ["read", "run"] },
  { "name": "dashboard", "token": "…", "permissions": ["read"] }
]
```

A request without a valid token gets 401, also from this Mac. A tool the token has no permission for is left out of `tools/list` and refused with the permission it needs. A permission with a misspelled name grants nothing, and a tool not yet classified in `src-tauri/src/mcp_access.rs` needs `system` (a test checks that every tool is classified). The first start after an update turns the old `mcp-token` into a token named `default` with every permission. Make another token with `uuidgen | tr -d - | tr A-Z a-z` and revoke one by deleting its entry. Other devices connect with this Mac's IP (`ipconfig getifaddr en0`):

```sh
claude mcp add --transport http serenay-deploy http://<mac-ip>:47321/mcp --header "Authorization: Bearer <token>"
```

Deploys, runs and tests show in the app as usual; `status` follows them. Keys and webhooks are only set in the app, never through MCP. Tokens are managed in Settings, MCP, or in a browser: `token_manager_link` (needs the `admin` permission) returns a link valid for 15 minutes on the local network. The tokens themselves cannot be changed through MCP calls.

## Project structure

```
src/                    SvelteKit UI code
├─ lib/components/      UI components
├─ lib/i18n/            EN/TR translations and locale store
├─ lib/stores/          Svelte 5 runes-based state
└─ routes/              Page routes

src-tauri/               Rust (Tauri) backend
├─ src/appstoreconnect/  App Store Connect API client
├─ src/commands/         Tauri commands exposed to the frontend
├─ src/deploy/           Deploy process management
├─ src/firebase/         Firebase CLI integration
├─ src/workspace/        Workspace detection and adapters
└─ scripts/              Fastlane-based Ruby deploy scripts
```

## Contributing

Contributions are welcome. Please open an issue describing what you'd like to change before starting work. Before submitting a pull request:

1. Fork the repo and create a feature branch.
2. Run `npm run check` for type checking.
3. Write a clear PR description explaining your changes.

## License

[MIT](LICENSE)
