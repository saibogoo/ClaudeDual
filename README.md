# ClaudexDual

[English](README.md) · [简体中文](README_zh.md) · [Download](https://github.com/saibogoo/ClaudeDual/releases/latest) · [Changelog](CHANGELOG.md)

Run **Claude Desktop and Codex** with third-party models on macOS. The sidebar shows both isolated instances at a glance. Select a client to switch its status view, model settings, and logs together.

![Claude running and Codex stopped, using sample data](docs/screenshots/status.png)

## Install and get started

You need macOS 13 or later and a copy of Claude Desktop or Codex for each client you plan to use. The local proxy also requires Python 3.

1. Open the [latest DMG](https://github.com/saibogoo/ClaudeDual/releases/latest) and drag ClaudexDual to Applications. If macOS blocks the first launch, see the [installation guide](docs/安装说明.md).
2. Select a client in the sidebar. Open **Configuration → New Profile** (配置 → 新建配置), name the profile, and choose a mode under **Advanced Settings** (高级设置).
3. For local proxy or direct connections, enter the provider URL and API key. The Claude URL is on the main form and the Codex URL is under Advanced Settings. For CC Switch, enter the gateway URL.
4. Set the upstream models and click **Create and Activate** (创建并激活). For an existing profile, save your changes and make sure the profile is active.
5. Open **Status** (状态). If prompted, click **Initialize** (一键初始化) to enable Claude Developer Mode or prepare the isolated Codex environment. Then click **Start Claude** or **Start Codex**.

Both clients share the profile list and active profile. Each profile has one API key and connection mode, with separate endpoints and model settings for each client. If your providers require different keys, create or duplicate a profile and switch before launching the corresponding client.

## Choose a connection mode

| Mode | Request path | When to use it |
| --- | --- | --- |
| Local proxy | Client → built-in Python proxy → provider | Map model names or translate authentication headers. Default local ports are `3456` for Claude and `3460` for Codex. Change them in Advanced Settings. |
| CC Switch | Client → [CC-Switch](https://github.com/farion1231/cc-switch) | Manage authentication and routing in an existing gateway. Check that it accepts the selected models. The default gateway is `http://127.0.0.1:15721`. |
| Direct | Client → provider | The provider accepts the client protocol directly. Claude sends one upstream model ID and Codex uses the request IDs in its catalog. |

**Check protocol support first.** Claude requires Anthropic Messages (`/v1/messages`). Codex requires OpenAI Responses (`/v1/responses`). A Chat Completions-only endpoint is insufficient. The built-in proxy handles model mapping and authentication without converting between protocols.

## Configure models

### Claude aliases and routing

With the local proxy, set a display alias and upstream model for each of Fable, Opus, Sonnet, and Haiku. Unmatched requests use the Subagent target. The **1M** checkbox declares support for a million-token context window. Actual availability depends on the client and provider.

- The [bundled aliases](Resources/claude_aliases.json) currently cover Fable 5.2, Opus 5.5, Sonnet 5.5, and Haiku 5.5. Upgrades migrate previous defaults while preserving custom names, upstream models, and 1M settings. The local proxy also recognizes old aliases in existing conversations.
- To fill blank names, click **Update aliases** (更新为官方最新别名) and save. This uses the alias list bundled with your installed app.
- **Fetch Models** (获取模型列表) only loads choices. The Claude-only **Set All to First** (全部设为首个) replaces every upstream target with the first result and leaves display names intact.

### Codex model catalog

Click **Add Model** (添加模型) and enter a menu label and request model ID for each entry. For example, the menu can show `Example Pro` while requests use `example-pro`. Fetching models only populates choices. It never adds or changes menu entries automatically. Save and restart the isolated instance to load the catalog.

Choose reasoning effort in Codex. ClaudexDual preserves the saved selection when regenerating the isolated configuration.

| Codex model catalog | Claude runtime logs |
| --- | --- |
| ![Sample Codex configuration](docs/screenshots/configuration.png) | ![Sample Claude logs](docs/screenshots/logs.png) |

## Isolation and credentials

- Claude uses `--user-data-dir` with `~/Library/Application Support/ClaudeDual-3p`. Gateway settings and visible models live in its `configLibrary/` directory. Use `coworkEgressAllowedHosts` to restrict outbound Cowork access.
- Codex uses a separate `CODEX_HOME` and desktop data directory under `~/Library/Application Support/ClaudeDual/CodexInstances/default/`.
- Keys are stored in macOS Keychain. Browsing profiles does not read the key. Leaving the field blank when editing keeps the saved key. **In direct mode, Claude’s isolated gateway file contains the actual key. Codex receives its key through a launch environment variable.** Redact sensitive information before sharing files or logs.
- Requests go to the selected provider or gateway. Review its data handling policies before use.

## Updates

ClaudexDual checks GitHub Releases at startup. You can also check under **About → Online Update** (关于 → 在线升级). **Download and Install** verifies the file size and SHA-256 before replacing and relaunching the app. If the update fails, install the DMG manually from the release page.

When upgrading manually from ClaudeDual, verify that ClaudexDual works before removing the old ClaudeDual.app. Keep your user data. The repository URL and internal identifiers still use ClaudeDual.

## Build from source

Install Xcode Command Line Tools and run either command from the repository root. For everyday use, package the full app to include the icon, alias catalog, and proxy script.

```bash
# Package the full app
tools/PackageApp.sh

# Compile only the executable
swiftc -parse-as-library -module-cache-path /private/tmp/claude-dual-swift-module-cache ClaudexDualApp.swift -o ClaudexDual
```

## 📚 Documentation

- [第三方模型配置指南](docs/第三方模型配置指南.md) — Full guide to Developer Mode and third-party inference (Chinese)
- [Codex 隔离实例](docs/Codex隔离实例.md) — Share inference profiles while isolating Codex state and desktop data (Chinese)
- [安装说明](docs/安装说明.md) — Installation notes (Chinese)
- [发布流程规范](docs/发布流程规范.md) — Release process and versioning rules (Chinese)

## 🤝 Contributing

Welcome to submit Issues and Pull Requests to improve ClaudexDual!

## 📄 License

[MIT License](LICENSE)
