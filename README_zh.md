# ClaudexDual

[English](README.md) · [简体中文](README_zh.md) · [下载最新版](https://github.com/saibogoo/ClaudeDual/releases/latest) · [更新日志](CHANGELOG.md)

在 macOS 上用第三方模型运行 **Claude Desktop 和 Codex**。侧栏同时显示两个隔离实例的运行状态。点击客户端图标，状态、模型配置和日志会一起切换。

![Claude 正在运行，Codex 尚未启动（示例数据）](docs/screenshots/status.png)

## 安装与快速上手

需要 macOS 13 或更高版本，并安装要使用的 Claude Desktop 或 Codex。本地代理还需要 Python 3。

1. 下载并打开 [最新 DMG](https://github.com/saibogoo/ClaudeDual/releases/latest)，将 ClaudexDual 拖入「应用程序」。首次打开遇到系统拦截时，请参阅[安装说明](docs/安装说明.md)。
2. 在侧栏选择客户端，打开「配置 → 新建配置」。填写配置名称，在「高级设置」中选择代理模式。
3. 使用本地代理或直连时，填写服务商的 API 地址和密钥。Claude 地址在主表单，Codex 地址在「高级设置」。使用 CC Switch 时，填写网关地址。
4. 设置实际请求模型，点击「创建并激活」。使用已有配置时，保存修改并确认它是当前配置。
5. 回到「状态」。若显示「需要初始化」，点击「一键初始化」，为 Claude 开启开发者模式或为 Codex 创建隔离环境。然后点击「启动 Claude」或「启动 Codex」。

两个客户端共享配置列表和当前配置。每份配置共用一个 API Key 和代理模式，两个客户端的 API 地址和模型可分别设置。若服务商要求不同密钥，可新建或复制配置，在启动对应客户端前切换。

## 选择连接模式

| 模式 | 请求路径 | 适用场景 |
| --- | --- | --- |
| 本地代理 | 客户端 → 内置 Python 代理 → 上游 | 需要转换认证头或映射模型名。默认监听本机端口 Claude `3456`、Codex `3460`，可在高级设置中修改。 |
| CC Switch | 客户端 → [CC-Switch](https://github.com/farion1231/cc-switch) | 已在网关管理认证和路由。确认网关能识别所选模型，默认地址为 `http://127.0.0.1:15721`。 |
| 直连 | 客户端 → 上游 | 服务商直接支持客户端协议。Claude 使用一个实际请求模型，Codex 使用模型目录中的请求模型。 |

**先确认接口协议。** Claude 需要 Anthropic Messages（`/v1/messages`），Codex 需要 OpenAI Responses（`/v1/responses`）。仅支持 Chat Completions 的服务无法直接使用。内置代理可以映射模型和处理认证，不做协议转换。

## 模型配置

### Claude 别名与路由

使用本地代理时，可为 Fable、Opus、Sonnet 和 Haiku 分别填写显示名称与实际请求模型。未匹配的请求使用 Subagent 的目标模型。勾选「1M」可声明百万上下文支持，实际可用长度取决于客户端和上游。

- [内置别名表](Resources/claude_aliases.json)当前使用 Fable 5.2、Opus 5.5、Sonnet 5.5 和 Haiku 5.5。升级会迁移旧版默认别名，保留自定义名称、请求模型和 1M 设置。本地代理也能识别历史会话中的旧别名。
- 如需补齐空白名称，点击「更新为官方最新别名」并保存。按钮使用当前应用内置的别名表。
- 「获取模型列表」只加载候选项。仅 Claude 提供「全部设为首个」，会把所有映射的实际请求模型覆盖为列表第一项，显示名称保持不变。

### Codex 模型目录

点击「添加模型」，为每项填写「菜单显示名」和「实际请求模型」。例如，菜单可显示 `Example Pro`，请求时发送 `example-pro`。获取列表只提供候选项，不会自动添加或修改菜单条目。保存后重新启动隔离实例以加载目录。

思考等级在 Codex 客户端中选择。ClaudexDual 重新生成隔离配置时会保留已保存的选择。

| Codex 模型目录 | Claude 运行日志 |
| --- | --- |
| ![Codex 配置示例](docs/screenshots/configuration.png) | ![Claude 日志示例](docs/screenshots/logs.png) |

## 隔离与密钥

- Claude 通过 `--user-data-dir` 使用独立的 `~/Library/Application Support/ClaudeDual-3p`。网关和模型列表写入该目录的 `configLibrary/`。可通过 `coworkEgressAllowedHosts` 限制 Cowork 出站访问。
- Codex 在 `~/Library/Application Support/ClaudeDual/CodexInstances/default/` 下使用独立的 `CODEX_HOME` 和桌面数据目录。
- 密钥保存在 macOS 钥匙串。浏览配置不会主动读取密钥，编辑时留空会保留原密钥。**直连时，Claude 的隔离网关配置会包含真实密钥，Codex 通过启动环境变量接收密钥。** 分享配置和日志前请先脱敏。
- 请求内容会发送到所选服务商或网关，请确认其数据处理政策。

## 升级

启动时自动检查 GitHub Releases，也可在「关于 → 在线升级」手动检查。点击「下载并安装」后，应用会校验文件大小和 SHA-256，再替换并重启。自动升级失败时可从发布页下载 DMG 手动安装。

从 ClaudeDual 手动升级时，先确认 ClaudexDual 能正常使用，再移除旧的 ClaudeDual.app。保留用户数据，仓库地址和内部标识仍沿用 ClaudeDual。

## 从源码构建

安装 Xcode 命令行工具后，在仓库根目录执行以下任一命令。日常使用推荐打包为包含图标、别名表和代理脚本的完整应用。

```bash
# 打包完整应用
tools/PackageApp.sh

# 仅编译可执行文件
swiftc -parse-as-library -module-cache-path /private/tmp/claude-dual-swift-module-cache ClaudexDualApp.swift -o ClaudexDual
```

## 📚 文档

- [第三方模型配置指南](docs/第三方模型配置指南.md) —— Developer Mode 与第三方推理完整指南
- [Codex 隔离实例](docs/Codex隔离实例.md) —— 共享推理配置，隔离第二个 Codex 的状态与桌面数据
- [安装说明](docs/安装说明.md) —— 安装与常见问题
- [发布流程规范](docs/发布流程规范.md) —— 打包发布流程与版本号规则

## 🤝 贡献

欢迎提交 Issue 和 Pull Request 来改进 ClaudexDual！

## 📄 许可证

[MIT License](LICENSE)
