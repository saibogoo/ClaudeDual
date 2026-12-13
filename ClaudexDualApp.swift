import SwiftUI
import AppKit
import CryptoKit
import Darwin
import Security

enum ManagedClient: String, Codable, CaseIterable, Identifiable {
    case claude
    case codex

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        }
    }

    var desktopTitle: String {
        switch self {
        case .claude: return "Claude Desktop"
        case .codex: return "Codex Desktop"
        }
    }

    var icon: String {
        switch self {
        case .claude: return "sparkles"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        }
    }
}

// MARK: - Config Profile Model

struct ModelMapping: Identifiable, Codable, Equatable {
    var role: String
    var displayName: String
    var requestModel: String
    var supportsOneMillion: Bool
    var mapReasoningEffort: Bool? = nil

    var id: String { role }

    static let roles = ["Sonnet", "Opus", "Fable", "Haiku", "Subagent"]

    // Rows the user added beyond the fixed role set; only these can be removed.
    var isCustom: Bool { !Self.roles.contains(role) }

    var mapsReasoningEffortByDefault: Bool {
        requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", omittingEmptySubsequences: false)
            .last?.hasPrefix("sensenova-") == true
    }
}

// Codex sends whichever model ID the user picks in its desktop app, so extra
// rows route additional incoming IDs (e.g. Codex built-in model names) to
// their own upstream models instead of the profile fallback.
struct CodexModelMapping: Identifiable, Codable, Equatable {
    var id: UUID
    var localModel: String
    var requestModel: String
}

struct CodexBuiltinModel: Identifiable {
    let id: String
    let displayName: String
}

// A user-managed row projected into Codex's model_catalog_json. The request
// model is the catalog slug Codex sends; the display name is presentation only.
struct CodexCatalogModel: Identifiable, Codable, Equatable {
    var id: UUID
    var displayName: String
    var requestModel: String

    // v1.3.4 requires this key. Current clients manage reasoning effort themselves.
    var reasoningLevel: String = ""

    init(id: UUID, displayName: String, requestModel: String) {
        self.id = id
        self.displayName = displayName
        self.requestModel = requestModel
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        displayName = try values.decode(String.self, forKey: .displayName)
        requestModel = try values.decode(String.self, forKey: .requestModel)
        reasoningLevel = try values.decodeIfPresent(String.self, forKey: .reasoningLevel) ?? ""
    }

    static func clientEffortLine(in toml: String) -> String? {
        for line in toml.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[") { break }
            if text.range(of: #"^model_reasoning_effort\s*=\s*("[a-z0-9_-]+"|'[a-z0-9_-]+')\s*(#.*)?$"#,
                          options: .regularExpression) != nil { return text }
        }
        return nil
    }
}

// Wire IDs Codex Desktop sends for its built-in menu entries. The picker shows
// friendlier names ("6 Luna") that never appear on the wire, so extra
// mappings need these IDs to match; observed in isolated-instance logs.
let knownCodexBuiltins: [CodexBuiltinModel] = [
    CodexBuiltinModel(id: "gpt-6-astra", displayName: "6 Astra"),
    CodexBuiltinModel(id: "gpt-6-sol", displayName: "6 Sol"),
    CodexBuiltinModel(id: "gpt-6-luna", displayName: "6 Luna"),
    CodexBuiltinModel(id: "gpt-5.6-sol", displayName: "5.6 Sol"),
    CodexBuiltinModel(id: "gpt-5.6-terra", displayName: "5.6 Terra"),
    CodexBuiltinModel(id: "gpt-5.6-luna", displayName: "5.6 Luna"),
    CodexBuiltinModel(id: "gpt-5.5", displayName: "5.5"),
]

struct ConfigProfile: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var apiBaseUrl: String
    var apiKey: String
    var authScheme: String?
    var modelName: String
    // Legacy comma-separated aliases retained for backwards-compatible decode.
    var modelMappingNames: String? = nil
    // Role-based aliases, upstream request models, and context declarations.
    var modelMappings: [ModelMapping]? = nil
    // Codex has one independent local model ID and upstream target. Codex
    // Desktop currently renders custom providers as "Custom" instead of using
    // this ID as a user-facing model label.
    var codexDisplayName: String? = nil
    var codexRequestModel: String? = nil
    // Extra incoming-model → upstream pairs for Codex beyond the primary one.
    var codexExtraMappings: [CodexModelMapping]? = nil
    // Curated models shown in Codex's own model picker.
    var codexModelCatalog: [CodexCatalogModel]? = nil
    var allowedHosts: String

    // Proxy mode: nil or "localProxy" = built-in proxy, "ccSwitch" = CC-Switch gateway
    var proxyMode: String?
    var ccSwitchUrl: String?
    // Keep the legacy apiBaseUrl for backwards-compatible decoding. New
    // profiles store the protocol-specific endpoints separately.
    var claudeApiBaseUrl: String? = nil
    var codexApiBaseUrl: String? = nil
    // Kept only so profiles written by the short-lived split configuration build still decode.
    // Configuration profiles are shared by Claude and Codex.
    var client: ManagedClient? = nil

    static let defaultUpstreamModel = "provider-default-model"
    static let defaultCcSwitchUrl = "http://127.0.0.1:15721"
    struct AliasEntry: Decodable {
        let role: String
        let current: String
        let previous: [String]
    }

    static let aliasCatalog: [AliasEntry] = {
        let url = Bundle.main.url(forResource: "claude_aliases", withExtension: "json")
            ?? Bundle.main.bundleURL.appendingPathComponent("Resources/claude_aliases.json")
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([AliasEntry].self, from: data),
              entries.count == ModelMapping.roles.count - 1,
              Set(entries.map(\.role)) == Set(ModelMapping.roles.filter { $0 != "Subagent" }),
              entries.allSatisfy({ !$0.current.isEmpty }) else { return [] }
        return entries
    }()
    static let defaultRoleDisplayNames = Dictionary(uniqueKeysWithValues: aliasCatalog.map { ($0.role, $0.current) })
    static let previousRoleAliases = Dictionary(uniqueKeysWithValues: aliasCatalog.map { ($0.role, $0.previous) })

    static func makeDefault() -> ConfigProfile {
        ConfigProfile(
            id: UUID(),
            name: "Default Gateway",
            apiBaseUrl: "https://coding.dashscope.aliyuncs.com/apps/anthropic",
            apiKey: "",
            authScheme: "bearer",
            modelName: defaultUpstreamModel,
            allowedHosts: "*",
            claudeApiBaseUrl: "https://coding.dashscope.aliyuncs.com/apps/anthropic",
            codexApiBaseUrl: "https://coding.dashscope.aliyuncs.com/v1"
        )
    }

    var effectiveAuthScheme: String {
        authScheme ?? "bearer"
    }

    var effectiveApiBaseUrl: String {
        apiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Claude sends Anthropic Messages requests, while Codex sends OpenAI
    // Responses requests. Alibaba exposes both protocols under different
    // paths, so keep the profile's entered URL but select the protocol-specific
    // endpoint at launch time.
    var effectiveClaudeApiBaseUrl: String {
        let explicit = claudeApiBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !explicit.isEmpty { return explicit }
        return Self.alibabaBaseUrl(effectiveApiBaseUrl, transport: .anthropic)
    }

    var effectiveCodexApiBaseUrl: String {
        let explicit = codexApiBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !explicit.isEmpty { return explicit }
        return effectiveApiBaseUrl
    }

    private enum AlibabaProtocol {
        case anthropic
        case openAI
    }

    private static func alibabaBaseUrl(_ rawValue: String, transport: AlibabaProtocol) -> String {
        guard var components = URLComponents(string: rawValue),
              let host = components.host?.lowercased(),
              host.hasSuffix("aliyuncs.com"),
              !host.isEmpty else {
            return rawValue
        }

        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard path == "v1" || path == "compatible-mode/v1" || path == "apps/anthropic" else {
            return rawValue
        }

        switch transport {
        case .anthropic:
            guard path == "v1" || path == "compatible-mode/v1" else { return rawValue }
            components.path = "/apps/anthropic"
        case .openAI:
            guard path == "apps/anthropic" else { return rawValue }
            let isCodingPlanHost = host == "coding.dashscope.aliyuncs.com"
            components.path = isCodingPlanHost ? "/v1" : "/compatible-mode/v1"
        }

        return components.string ?? rawValue
    }

    var effectiveApiKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveUpstreamModel: String {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return Self.defaultUpstreamModel
    }

    var effectiveModelMappings: [ModelMapping] {
        Self.updatingAliases(normalizedModelMappings, fillEmpty: false)
    }

    static func updatingAliases(_ rows: [ModelMapping], fillEmpty: Bool) -> [ModelMapping] {
        let taken = Set(rows.map { $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines) })
        return rows.map { row in
            let name = row.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (fillEmpty && name.isEmpty) || Self.previousRoleAliases[row.role]?.contains(name) == true,
                  let current = Self.defaultRoleDisplayNames[row.role],
                  !taken.contains(current) else { return row }
            var updated = row
            updated.displayName = current
            return updated
        }
    }

    private var normalizedModelMappings: [ModelMapping] {
        let stored = modelMappings ?? []
        if !stored.isEmpty {
            let fixed = ModelMapping.roles.map { role in
                if var mapping = stored.first(where: { $0.role == role }) {
                    mapping.displayName = mapping.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                    mapping.requestModel = mapping.requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    if mapping.requestModel.isEmpty { mapping.requestModel = effectiveUpstreamModel }
                    if role == "Subagent" { mapping.displayName = "" }
                    return mapping
                }
                return defaultModelMapping(for: role)
            }
            // User-added rows keep their stored order after the fixed roles.
            let extras = stored
                .filter { mapping in mapping.isCustom && !mapping.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { mapping -> ModelMapping in
                    var normalized = mapping
                    normalized.displayName = mapping.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                    normalized.requestModel = mapping.requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    if normalized.requestModel.isEmpty { normalized.requestModel = effectiveUpstreamModel }
                    return normalized
                }
            return fixed + extras
        }

        let legacyNames = modelMappingNames?
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        var legacyIndex = 0
        return ModelMapping.roles.map { role in
            var mapping = defaultModelMapping(for: role)
            if role != "Subagent", legacyIndex < legacyNames.count {
                mapping.displayName = legacyNames[legacyIndex]
                legacyIndex += 1
            }
            return mapping
        }
    }

    private func defaultModelMapping(for role: String) -> ModelMapping {
        ModelMapping(
            role: role,
            displayName: role == "Subagent" ? "" : (Self.defaultRoleDisplayNames[role] ?? ""),
            requestModel: effectiveUpstreamModel,
            supportsOneMillion: false
        )
    }

    var effectiveModelMappingNames: [String] {
        let names: [String] = effectiveModelMappings.compactMap { mapping -> String? in
            guard mapping.role != "Subagent", !mapping.displayName.isEmpty else { return nil }
            return mapping.displayName
        }
        return names.reduce(into: [String]()) { names, name in
            if !names.contains(name) { names.append(name) }
        }
    }

    private var effectiveModelMappingRoutes: [String: ModelMapping] {
        effectiveModelMappings.reduce(into: [String: ModelMapping]()) { result, mapping in
            guard mapping.role != "Subagent", !mapping.displayName.isEmpty else { return }
            // Route historical conversations without advertising duplicate models.
            // Explicit mappings always win, regardless of row order.
            if mapping.displayName == Self.defaultRoleDisplayNames[mapping.role] {
                for alias in Self.previousRoleAliases[mapping.role] ?? [] where result[alias] == nil {
                    result[alias] = mapping
                }
            }
            result[mapping.displayName] = mapping
        }
    }

    var effectiveModelMappingTargets: [String: String] {
        effectiveModelMappingRoutes.mapValues(\.requestModel)
    }

    var reasoningEffortOverrides: [String: Bool] {
        effectiveModelMappingRoutes.compactMapValues(\.mapReasoningEffort)
    }

    var fallbackReasoningEffortOverride: Bool? {
        effectiveModelMappings.first(where: { $0.role == "Subagent" })?.mapReasoningEffort
    }

    var effectiveOneMillionModels: [String] {
        effectiveModelMappings.compactMap { mapping in
            guard mapping.role != "Subagent", mapping.supportsOneMillion, !mapping.displayName.isEmpty else { return nil }
            return mapping.displayName
        }
    }

    var effectiveFallbackModel: String {
        effectiveModelMappings.first(where: { $0.role == "Subagent" })?.requestModel ?? effectiveUpstreamModel
    }

    // Upstream models the Claude roles actually request, deduplicated in role
    // order. Direct mode bypasses the proxy, so the single client model is
    // what reaches the upstream.
    var effectiveClaudeUpstreamModels: [String] {
        if isDirectMode { return [effectiveUpstreamModel] }
        var targets: [String] = []
        for mapping in effectiveModelMappings where !mapping.requestModel.isEmpty {
            if !targets.contains(mapping.requestModel) { targets.append(mapping.requestModel) }
        }
        return targets.isEmpty ? [effectiveUpstreamModel] : targets
    }

    var effectiveCodexDisplayName: String {
        let configured = codexDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return configured.isEmpty ? effectiveUpstreamModel : configured
    }

    var effectiveCodexRequestModel: String {
        let configured = codexRequestModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return configured.isEmpty ? effectiveUpstreamModel : configured
    }

    var effectiveCodexExtraMappings: [CodexModelMapping] {
        (codexExtraMappings ?? []).compactMap { mapping in
            let localModel = mapping.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !localModel.isEmpty, localModel != effectiveCodexDisplayName else { return nil }
            var normalized = mapping
            normalized.localModel = localModel
            normalized.requestModel = mapping.requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.requestModel.isEmpty { normalized.requestModel = effectiveCodexRequestModel }
            return normalized
        }
    }

    // Old profiles are upgraded in memory from their primary pair and custom
    // extra mappings. Saving persists the new catalog without dropping legacy fields.
    var effectiveCodexModelCatalog: [CodexCatalogModel] {
        if let stored = codexModelCatalog {
            return stored.map { entry in
                let displayName = entry.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let requestModel = entry.requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
                var normalized = entry
                normalized.displayName = displayName
                normalized.requestModel = requestModel
                return normalized
            }
        }

        var entries = [CodexCatalogModel(
            id: UUID(),
            displayName: effectiveCodexDisplayName,
            requestModel: effectiveCodexRequestModel
        )]
        for mapping in effectiveCodexExtraMappings where !knownCodexBuiltins.contains(where: { $0.id == mapping.localModel }) {
            guard !entries.contains(where: { $0.requestModel == mapping.requestModel }) else { continue }
            entries.append(CodexCatalogModel(
                id: mapping.id,
                displayName: mapping.localModel,
                requestModel: mapping.requestModel
            ))
        }
        return entries
    }

    // Incoming Codex model ID → upstream model, primary pair winning on clash.
    var effectiveCodexModelMappingTargets: [String: String] {
        var targets = effectiveCodexExtraMappings.reduce(into: [String: String]()) { result, mapping in
            result[mapping.localModel] = mapping.requestModel
        }
        targets[effectiveCodexDisplayName] = effectiveCodexRequestModel
        for entry in effectiveCodexModelCatalog {
            guard !entry.displayName.isEmpty, !entry.requestModel.isEmpty else { continue }
            targets[entry.requestModel] = entry.requestModel
        }
        return targets
    }

    var effectiveCodexModelNames: [String] {
        effectiveCodexModelCatalog.filter { !$0.displayName.isEmpty && !$0.requestModel.isEmpty }
            .map(\.requestModel).reduce(into: []) { names, model in
            if !names.contains(model) { names.append(model) }
        }
    }

    var effectiveProxyMode: String {
        proxyMode ?? "localProxy"
    }

    var effectiveCcSwitchUrl: String {
        let url = ccSwitchUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return url.isEmpty ? Self.defaultCcSwitchUrl : url
    }

    var isCcSwitchMode: Bool {
        effectiveProxyMode == "ccSwitch"
    }

    var isDirectMode: Bool {
        effectiveProxyMode == "direct"
    }

    var effectiveClaudeClientModelNames: [String] {
        isDirectMode ? [effectiveUpstreamModel] : effectiveModelMappingNames
    }

    var effectiveCodexClientModel: String {
        effectiveCodexModelCatalog.first(where: { !$0.displayName.isEmpty && !$0.requestModel.isEmpty })?.requestModel
            ?? effectiveCodexRequestModel
    }

    var maskedApiKey: String {
        let key = effectiveApiKey
        if key.count > 16 {
            return String(key.prefix(12)) + "****" + String(key.suffix(4))
        }
        return key
    }
}

// Versioned recovery copies never contain credential values.
struct ProfileArchive: Codable {
    let version: Int
    let profiles: [ConfigProfile]
    let active: UUID?

    init(_ profiles: [ConfigProfile], active: UUID?) {
        version = 1
        self.profiles = profiles.map { var p = $0; p.apiKey = ""; return p }
        self.active = active
    }

    static func valid(_ profiles: [ConfigProfile]) -> Bool {
        !profiles.isEmpty && Set(profiles.map(\.id)).count == profiles.count
    }

    static func salvage(_ data: Data?) -> [ConfigProfile] {
        guard let data, let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        var seen = Set<UUID>()
        return rows.compactMap { row in
            guard row is [String: Any], let bytes = try? JSONSerialization.data(withJSONObject: row),
                  let p = try? JSONDecoder().decode(ConfigProfile.self, from: bytes),
                  seen.insert(p.id).inserted else { return nil }
            return p
        }
    }

    static func read(_ url: URL) throws -> Self {
        let archive = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard archive.version == 1, valid(archive.profiles),
              archive.profiles.allSatisfy({ $0.apiKey.isEmpty }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return archive
    }

    static func history(_ directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("profiles-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func write(to url: URL) throws {
        guard Self.valid(profiles) else { throw CocoaError(.fileWriteUnknown) }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(self)
        if fm.fileExists(atPath: url.path) {
            _ = try Self.read(url)
            let previous = try Data(contentsOf: url)
            if previous == bytes { return }
            let name = "profiles-\(Date().timeIntervalSince1970)-\(UUID().uuidString).json"
            try previous.write(to: dir.appendingPathComponent(name), options: .atomic)
        }
        try bytes.write(to: url, options: .atomic)
        for file in Self.history(dir).dropFirst(10) { try? fm.removeItem(at: file) }
    }
}

// MARK: - Log Types

enum LogType {
    case success, error, warning, info

    var color: Color {
        switch self {
        case .success: return AppTheme.success
        case .error: return AppTheme.danger
        case .warning: return AppTheme.warning
        case .info: return AppTheme.info
        }
    }

    var icon: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .error: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }
}

struct LogEntry: Identifiable {
    let id = UUID()
    let time: String
    let message: String
    let type: LogType
    let client: ManagedClient
}

// MARK: - GitHub Release Updates

private struct GitHubReleaseResponse: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: URL
    let publishedAt: Date?
    let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name, body, assets
        case htmlURL = "html_url"
        case publishedAt = "published_at"
    }
}

private struct GitHubReleaseAsset: Decodable {
    let name: String
    let browserDownloadURL: URL
    let size: Int64
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name, size, digest
        case browserDownloadURL = "browser_download_url"
    }
}

private struct AppUpdateManifest: Decodable {
    let version: String
    let tagName: String
    let title: String
    let notes: String
    let publishedAt: Date?
    let releaseURL: URL
    let asset: Asset

    struct Asset: Decodable {
        let name: String
        let url: URL
        let size: Int64
        let sha256: String
    }

    enum CodingKeys: String, CodingKey {
        case version, title, notes, asset
        case tagName = "tag_name"
        case publishedAt = "published_at"
        case releaseURL = "release_url"
    }
}

struct AppUpdateRelease: Identifiable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let releaseURL: URL
    let publishedAt: Date?
    fileprivate let asset: GitHubReleaseAsset

    var id: String { tagName }
}

private struct AppSemanticVersion: Comparable {
    let components: [Int]

    init?(_ rawValue: String) {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("v") {
            value.removeFirst()
        }
        value = String(value.split(separator: "-", maxSplits: 1).first ?? "")
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
            return nil
        }
        components = parts.compactMap { Int($0) }
        guard components.count == parts.count else { return nil }
    }

    static func < (lhs: AppSemanticVersion, rhs: AppSemanticVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }
}

private enum AppUpdateError: LocalizedError {
    case invalidResponse
    case server(Int)
    case invalidRelease
    case missingInstaller
    case untrustedDownloadURL
    case missingDigest
    case invalidDigest
    case sizeMismatch(expected: Int64, actual: Int64)
    case checksumMismatch
    case cannotOpenInstaller
    case mountFailed(String)
    case installerAppMissing
    case destinationNotWritable(String)
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "GitHub 返回了无法识别的响应。"
        case .server(let status): return "GitHub Release 请求失败（HTTP \(status)）。"
        case .invalidRelease: return "Release 版本号格式无效。"
        case .missingInstaller: return "最新 Release 中没有找到 DMG 安装包。"
        case .untrustedDownloadURL: return "Release 安装包地址不属于当前 GitHub 仓库。"
        case .missingDigest: return "Release 安装包缺少 SHA-256 摘要，已拒绝下载。"
        case .invalidDigest: return "Release 安装包的 SHA-256 摘要格式无效。"
        case .sizeMismatch(let expected, let actual):
            return "安装包大小不匹配（预期 \(expected) 字节，实际 \(actual) 字节）。"
        case .checksumMismatch: return "安装包 SHA-256 校验失败，文件可能不完整。"
        case .cannotOpenInstaller: return "安装包已下载，但无法自动打开。"
        case .mountFailed(let detail): return "无法挂载安装包：\(detail)"
        case .installerAppMissing: return "安装包中没有找到应用程序。"
        case .destinationNotWritable(let path): return "没有写入权限：\(path)"
        case .installFailed(let detail): return "自动安装失败：\(detail)"
        }
    }
}

@MainActor
final class AppUpdateManager: ObservableObject {
    @Published private(set) var isChecking = false
    @Published private(set) var isDownloading = false
    @Published private(set) var isInstalling = false
    @Published private(set) var availableRelease: AppUpdateRelease?
    @Published private(set) var latestRelease: AppUpdateRelease?
    @Published private(set) var downloadedInstallerURL: URL?
    @Published private(set) var statusMessage = "尚未检查更新"
    @Published private(set) var errorMessage: String?

    let currentVersion: String

    private let latestManifest = URL(string: "https://github.com/saibogoo/ClaudeDual/releases/latest/download/latest.json")!
    private let releasesAPI = URL(string: "https://api.github.com/repos/saibogoo/ClaudeDual/releases/latest")!
    private let releasesPage = URL(string: "https://github.com/saibogoo/ClaudeDual/releases")!
    private let latestReleasePage = URL(string: "https://github.com/saibogoo/ClaudeDual/releases/latest")!
    private let trustedDownloadPathPrefix = "/saibogoo/ClaudeDual/releases/download/"

    init(bundle: Bundle = .main) {
        currentVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    @discardableResult
    func checkForUpdates() async -> Bool {
        guard !isChecking else { return availableRelease != nil }
        isChecking = true
        errorMessage = nil
        statusMessage = "正在检查 GitHub Release…"
        defer { isChecking = false }

        do {
            let release = try await loadLatestRelease()
            guard let remoteVersion = AppSemanticVersion(release.tagName),
                  let installedVersion = AppSemanticVersion(currentVersion) else {
                throw AppUpdateError.invalidRelease
            }

            latestRelease = release
            if installedVersion < remoteVersion {
                availableRelease = release
                statusMessage = "发现新版本 \(release.tagName)"
                return true
            }

            availableRelease = nil
            statusMessage = "当前已是最新版本（v\(currentVersion)）"
            return false
        } catch {
            if let remoteTag = try? await loadLatestTagFromReleasePage(),
               let remoteVersion = AppSemanticVersion(remoteTag),
               let installedVersion = AppSemanticVersion(currentVersion) {
                availableRelease = nil
                if remoteVersion <= installedVersion {
                    errorMessage = nil
                    statusMessage = "当前已是最新版本（v\(currentVersion)）"
                    return false
                }
                errorMessage = "发现新版本 \(remoteTag)，但在线升级清单暂不可用，请打开 GitHub Release 手动升级。"
                statusMessage = "发现新版本 \(remoteTag)"
                return false
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            errorMessage = message
            statusMessage = "检查更新失败"
            return false
        }
    }

    func downloadAvailableUpdate() async {
        guard let release = availableRelease, !isDownloading, !isInstalling else { return }
        isDownloading = true
        errorMessage = nil
        downloadedInstallerURL = nil
        statusMessage = "正在下载 \(release.asset.name)…"
        defer { isDownloading = false }

        do {
            try validate(asset: release.asset)
            var request = URLRequest(url: release.asset.browserDownloadURL)
            request.timeoutInterval = 120
            request.setValue("ClaudexDual/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (temporaryURL, response) = try await URLSession.shared.download(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw AppUpdateError.invalidResponse
            }
            guard httpResponse.statusCode == 200 else {
                throw AppUpdateError.server(httpResponse.statusCode)
            }

            let values = try temporaryURL.resourceValues(forKeys: [.fileSizeKey])
            let actualSize = Int64(values.fileSize ?? 0)
            guard actualSize == release.asset.size else {
                throw AppUpdateError.sizeMismatch(expected: release.asset.size, actual: actualSize)
            }

            let expectedDigest = try sha256Digest(from: release.asset)
            let actualDigest = try sha256(of: temporaryURL)
            guard actualDigest.caseInsensitiveCompare(expectedDigest) == .orderedSame else {
                throw AppUpdateError.checksumMismatch
            }

            let destination = try uniqueDownloadDestination(filename: release.asset.name)
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            downloadedInstallerURL = destination
            await installDownloadedUpdate(installer: destination)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            errorMessage = message
            statusMessage = "下载更新失败"
        }
    }

    func openReleasePage() {
        NSWorkspace.shared.open(availableRelease?.releaseURL ?? latestRelease?.releaseURL ?? releasesPage)
    }

    private func loadLatestRelease() async throws -> AppUpdateRelease {
        do {
            return try await loadManifestRelease()
        } catch {
            return try await loadGitHubAPIRelease()
        }
    }

    private func loadManifestRelease() async throws -> AppUpdateRelease {
        var request = URLRequest(url: latestManifest)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ClaudexDual/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            throw AppUpdateError.server(httpResponse.statusCode)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(AppUpdateManifest.self, from: data)
        guard AppSemanticVersion(manifest.version) != nil,
              AppSemanticVersion(manifest.tagName) == AppSemanticVersion(manifest.version) else {
            throw AppUpdateError.invalidRelease
        }
        let asset = GitHubReleaseAsset(
            name: manifest.asset.name,
            browserDownloadURL: manifest.asset.url,
            size: manifest.asset.size,
            digest: "sha256:\(manifest.asset.sha256)"
        )
        try validate(asset: asset)
        return AppUpdateRelease(
            tagName: manifest.tagName,
            version: manifest.version,
            title: manifest.title,
            notes: manifest.notes.trimmingCharacters(in: .whitespacesAndNewlines),
            releaseURL: manifest.releaseURL,
            publishedAt: manifest.publishedAt,
            asset: asset
        )
    }

    private func loadGitHubAPIRelease() async throws -> AppUpdateRelease {
        var request = URLRequest(url: releasesAPI)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ClaudexDual/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            throw AppUpdateError.server(httpResponse.statusCode)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let responseRelease = try decoder.decode(GitHubReleaseResponse.self, from: data)
        guard AppSemanticVersion(responseRelease.tagName) != nil else {
            throw AppUpdateError.invalidRelease
        }
        guard let asset = responseRelease.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }) else {
            throw AppUpdateError.missingInstaller
        }
        try validate(asset: asset)
        return AppUpdateRelease(
            tagName: responseRelease.tagName,
            version: responseRelease.tagName.hasPrefix("v") ? String(responseRelease.tagName.dropFirst()) : responseRelease.tagName,
            title: responseRelease.name ?? "ClaudexDual \(responseRelease.tagName)",
            notes: responseRelease.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "本版本未提供更新说明。",
            releaseURL: responseRelease.htmlURL,
            publishedAt: responseRelease.publishedAt,
            asset: asset
        )
    }

    private func loadLatestTagFromReleasePage() async throws -> String {
        var request = URLRequest(url: latestReleasePage)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("ClaudexDual/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200,
              let finalURL = httpResponse.url,
              finalURL.host?.lowercased() == "github.com",
              finalURL.path.contains("/saibogoo/ClaudeDual/releases/tag/") else {
            throw AppUpdateError.invalidResponse
        }
        let tag = finalURL.lastPathComponent.removingPercentEncoding ?? finalURL.lastPathComponent
        guard AppSemanticVersion(tag) != nil else { throw AppUpdateError.invalidRelease }
        return tag
    }

    private func validate(asset: GitHubReleaseAsset) throws {
        guard asset.browserDownloadURL.scheme == "https",
              asset.browserDownloadURL.host?.lowercased() == "github.com",
              asset.browserDownloadURL.path.hasPrefix(trustedDownloadPathPrefix) else {
            throw AppUpdateError.untrustedDownloadURL
        }
        guard asset.name.lowercased().hasSuffix(".dmg"),
              asset.size > 0,
              asset.size <= 512 * 1024 * 1024 else {
            throw AppUpdateError.missingInstaller
        }
        _ = try sha256Digest(from: asset)
    }

    private func sha256Digest(from asset: GitHubReleaseAsset) throws -> String {
        guard let digest = asset.digest else { throw AppUpdateError.missingDigest }
        let parts = digest.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              parts[0].lowercased() == "sha256",
              parts[1].count == 64,
              parts[1].allSatisfy({ $0.isHexDigit }) else {
            throw AppUpdateError.invalidDigest
        }
        return parts[1]
    }

    private func sha256(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = handle.readData(ofLength: 1024 * 1024)
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 校验通过后自动完成安装：挂载 DMG、暂存新版本、由外部脚本在本进程退出后替换并重启。
    /// 任何一步失败都回退到打开 DMG 让用户手动拖拽。
    private func installDownloadedUpdate(installer: URL) async {
        isInstalling = true
        statusMessage = "正在安装更新…"
        let bundleURL = Bundle.main.bundleURL
        do {
            let plan = try await Task.detached(priority: .userInitiated) {
                try AppUpdateManager.prepareInstallation(installer: installer, currentBundle: bundleURL)
            }.value
            statusMessage = "更新已就绪，正在退出并重启…"
            try AppUpdateManager.launchReplacer(plan)
            // SwiftUI 更新弹窗可能阻止 AppKit 的退出请求。此时安装包已暂存，
            // 替换脚本已启动，管理器没有待执行的退出回调，直接结束当前进程。
            Darwin.exit(EXIT_SUCCESS)
        } catch {
            isInstalling = false
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            errorMessage = "\(message) 已打开安装包，请手动拖入“应用程序”完成升级。"
            statusMessage = "自动安装未完成，请手动安装"
            NSWorkspace.shared.open(installer)
        }
    }

    fileprivate struct InstallPlan {
        let stagedApp: URL
        let destination: URL
        let scriptURL: URL
        let installer: URL
    }

    /// 挂载安装包并把新版本拷贝到临时目录，同时生成替换脚本。全部在后台线程执行。
    fileprivate nonisolated static func prepareInstallation(installer: URL, currentBundle: URL) throws -> InstallPlan {
        let work = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ClaudexDualUpdate-\(UUID().uuidString)")
        let mountPoint = work.appendingPathComponent("mount")
        let staging = work.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let mount = run("/usr/bin/hdiutil", ["attach", installer.path, "-nobrowse", "-readonly",
                                             "-mountpoint", mountPoint.path])
        guard mount.status == 0 else {
            throw AppUpdateError.mountFailed(mount.output.isEmpty ? "hdiutil 退出码 \(mount.status)" : mount.output)
        }
        defer { _ = run("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet", "-force"]) }

        let entries = (try? FileManager.default.contentsOfDirectory(at: mountPoint,
                                                                    includingPropertiesForKeys: nil)) ?? []
        guard let sourceApp = entries.first(where: { $0.pathExtension == "app" }) else {
            throw AppUpdateError.installerAppMissing
        }

        // 安装到当前应用所在目录；改名后新旧同名才会被覆盖。
        let installDir = currentBundle.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: installDir.path) else {
            throw AppUpdateError.destinationNotWritable(installDir.path)
        }

        let stagedApp = staging.appendingPathComponent(sourceApp.lastPathComponent)
        let copy = run("/usr/bin/ditto", [sourceApp.path, stagedApp.path])
        guard copy.status == 0 else {
            throw AppUpdateError.installFailed(copy.output.isEmpty ? "ditto 退出码 \(copy.status)" : copy.output)
        }
        // 下载来的包带隔离属性，不清除会被 Gatekeeper 拦下。
        _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", stagedApp.path])

        let destination = installDir.appendingPathComponent(sourceApp.lastPathComponent)
        let scriptURL = work.appendingPathComponent("install.sh")
        let script = replacementScript(destination: destination, stagedApp: stagedApp, work: work,
                                       installer: installer, parentPID: ProcessInfo.processInfo.processIdentifier)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return InstallPlan(stagedApp: stagedApp, destination: destination, scriptURL: scriptURL, installer: installer)
    }

    fileprivate nonisolated static func replacementScript(destination: URL, stagedApp: URL, work: URL,
                                                         installer: URL, parentPID: Int32) -> String {
        """
        #!/bin/bash
        set -u
        DEST=\(shellQuoted(destination.path))
        STAGED=\(shellQuoted(stagedApp.path))
        WORK=\(shellQuoted(work.path))
        INSTALLER=\(shellQuoted(installer.path))
        BACKUP="$DEST.oldversion.$$"
        trap 'rm -rf "$WORK"' EXIT

        for ((i=0; i<100; i++)); do
          kill -0 \(parentPID) 2>/dev/null || break
          sleep 0.2
        done
        # 超时绝不能覆盖仍在运行的应用。
        if kill -0 \(parentPID) 2>/dev/null; then
          open "$INSTALLER"
          exit 1
        fi

        if [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; then
          open "$INSTALLER"
          exit 1
        fi
        if [ -d "$DEST" ] && ! mv "$DEST" "$BACKUP"; then
          open "$INSTALLER"
          exit 1
        fi
        if ditto "$STAGED" "$DEST" && open -n "$DEST"; then
          rm -rf "$BACKUP"
          exit 0
        fi

        # 复制或启动请求失败，保留可用的旧版本。
        rm -rf "$DEST"
        if [ -d "$BACKUP" ] && mv "$BACKUP" "$DEST"; then
          open -n "$DEST"
        fi
        open "$INSTALLER"
        exit 1
        """
    }

    /// 以脱离父进程的方式启动替换脚本，使其在本应用退出后继续执行。
    fileprivate nonisolated static func launchReplacer(_ plan: InstallPlan) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [plan.scriptURL.path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
    }

    private nonisolated static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @discardableResult
    private nonisolated static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (task.terminationStatus, text)
    }

    private func uniqueDownloadDestination(filename: String) throws -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)

        let sourceName = (filename as NSString).deletingPathExtension
        let pathExtension = (filename as NSString).pathExtension
        var destination = downloads.appendingPathComponent(filename)
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = downloads.appendingPathComponent("\(sourceName)-\(suffix).\(pathExtension)")
            suffix += 1
        }
        return destination
    }
}

// MARK: - App Entry Point

@main
struct ClaudexDualApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1280, height: 760)
    }
}

extension View {
    /// One width rule for every tab, so switching tabs cannot shift the
    /// content sideways: capped, and pinned to the top-left of whatever
    /// space is left over.
    func pageContent() -> some View {
        self
            .frame(maxWidth: 1_480, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// `focusEffectDisabled()` only exists on macOS 14+, and the deployment
    /// target is 13.0.
    @ViewBuilder
    func withoutFocusRing() -> some View {
        if #available(macOS 14.0, *) {
            self.focusEffectDisabled()
        } else {
            self
        }
    }
}

// MARK: - Tab Enumeration

enum AppTab: String, CaseIterable {
    case status = "启动页"
    case configuration = "配置"
    case logs = "日志"
    case about = "关于"

    var icon: String {
        switch self {
        case .status: return "house"
        case .configuration: return "gearshape.2"
        case .logs: return "doc.text.below.ecg"
        case .about: return "info.circle"
        }
    }

    var subtitle: String {
        switch self {
        case .status: return "运行概览"
        case .configuration: return "模型与网关"
        case .logs: return "运行记录"
        case .about: return "版本信息"
        }
    }
}

// MARK: - Visual System

extension ManagedClient {
    var tint: Color { self == .claude ? AppTheme.accent : AppTheme.codex }
}

enum AppTheme {
    static let canvas = adaptive(light: rgb(250, 249, 246), dark: rgb(29, 28, 26))
    static let sidebar = adaptive(light: rgb(242, 239, 234), dark: rgb(38, 36, 33))
    static let surface = adaptive(light: rgb(255, 255, 255), dark: rgb(41, 39, 36))
    static let surfaceSoft = adaptive(light: rgb(251, 250, 248), dark: rgb(37, 35, 32))
    static let ink = adaptive(light: rgb(28, 27, 25), dark: rgb(242, 238, 231))
    static let inkSecondary = adaptive(light: rgb(74, 70, 62), dark: rgb(209, 203, 192))
    static let muted = adaptive(light: rgb(138, 133, 124), dark: rgb(159, 153, 143))
    static let border = adaptive(light: rgb(231, 226, 217), dark: rgb(58, 55, 50))
    static let borderSoft = adaptive(light: rgb(241, 237, 230), dark: rgb(52, 49, 45))
    static let danger = adaptive(light: rgb(214, 58, 63), dark: rgb(255, 105, 109))
    static let success = adaptive(light: rgb(18, 161, 80), dark: rgb(85, 201, 130))
    static let warning = adaptive(light: rgb(232, 137, 12), dark: rgb(242, 163, 60))
    static let accent = adaptive(light: rgb(138, 61, 15), dark: rgb(240, 174, 117))
    static let codex = adaptive(light: rgb(61, 74, 196), dark: rgb(159, 172, 255))
    static let info = accent

    private static func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
        NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
    }

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "亮色"
        case .dark: return "暗色"
        }
    }

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct AppCard: ViewModifier {
    var cornerRadius: CGFloat = 10
    var borderColor: Color = AppTheme.border

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(AppTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
    }
}

extension View {
    func appCard(cornerRadius: CGFloat = 10, borderColor: Color = AppTheme.border) -> some View {
        modifier(AppCard(cornerRadius: cornerRadius, borderColor: borderColor))
    }
}

// MARK: - Manager (Business Logic)

class ClaudexDualManager: ObservableObject {
    @Published var selectedClient: ManagedClient = .claude
    @Published var isClaudeInstalled = false
    @Published var isInstanceRunning = false
    @Published var isInstanceStarting = false
    @Published var isInstanceStopping = false
    @Published var isConfigured = false
    @Published var isDeveloperModeEnabled = false
    @Published var instancePID: String = ""
    @Published var isCodexInstalled = false
    @Published var isCodexInstanceRunning = false
    @Published var isCodexInstanceStarting = false
    @Published var isCodexInstanceStopping = false
    @Published var isCodexConfigured = false
    @Published var codexInstancePID: String = ""
    @Published var logs: [LogEntry] = []

    // Multi-config support
    @Published var profiles: [ConfigProfile] = []
    @Published var activeProfileId: UUID?

    // Proxy support
    @Published var isProxyRunning = false
    @Published var proxyPort: Int
    @Published var isCodexProxyRunning = false
    private var cachedCodexCatalogTemplate: [String: Any]?
    @Published var codexProxyPort: Int

    var activeProfile: ConfigProfile? {
        profiles.first { $0.id == activeProfileId }
    }

    private func activeProfile(for _: ManagedClient) -> ConfigProfile? {
        activeProfile
    }

    var sharedProfiles: [ConfigProfile] {
        profiles
    }

    var sharedActiveProfileId: UUID? {
        activeProfileId
    }

    var selectedIsInstalled: Bool {
        selectedClient == .claude ? isClaudeInstalled : isCodexInstalled
    }

    var selectedIsInstanceRunning: Bool {
        selectedClient == .claude ? isInstanceRunning : isCodexInstanceRunning
    }

    var selectedIsInstanceStarting: Bool {
        selectedClient == .claude ? isInstanceStarting : isCodexInstanceStarting
    }

    var selectedIsInstanceStopping: Bool {
        selectedClient == .claude ? isInstanceStopping : isCodexInstanceStopping
    }

    var selectedIsConfigured: Bool {
        selectedClient == .claude ? isConfigured : isCodexConfigured
    }

    var selectedIsEnvironmentReady: Bool {
        selectedClient == .claude ? isDeveloperModeEnabled : isCodexConfigured
    }

    var selectedInstancePID: String {
        selectedClient == .claude ? instancePID : codexInstancePID
    }

    var selectedIsProxyRunning: Bool {
        selectedClient == .claude ? isProxyRunning : isCodexProxyRunning
    }

    var selectedProxyPort: Int {
        selectedClient == .claude ? proxyPort : codexProxyPort
    }

    var selectedLogs: [LogEntry] {
        logs.filter { $0.client == selectedClient }
    }

    let dataDir: String
    let configDir: String
    let legacyDataDir: String
    let claudeApp = "/Applications/Claude.app"
    let claudeDownloadURL = URL(string: "https://claude.com/download")!
    let codexDownloadURL = URL(string: "https://chatgpt.com/download")!
    let codexDataDir: String
    let codexHomeDir: String
    let codexUserDataDir: String
    let configId = "7595758f-4aab-4d2e-9bf8-b0abfc5616e4"
    let localProxyApiKey = "claude-dual-local-proxy"

    private var proxyProcess: Process?
    private var proxyScriptPath: String?
    private var proxyConfigPath: String?
    private var codexProxyProcess: Process?
    private var codexProxyScriptPath: String?
    private var codexProxyConfigPath: String?
    // A key is fetched from Keychain at most once per profile while this app is
    // running.  In particular, do not ask once in Swift and then again from
    // every proxy/Codex child process.
    private var profileApiKeyCache: [UUID: String] = [:]
    private var attemptedKeychainLookups = Set<UUID>()
    private let proxyAPIKeyEnvironment = "CLAUDE_DUAL_PROXY_API_KEY"
    private let codexAPIKeyEnvironment = "CLAUDE_DUAL_CODEX_API_KEY"

    @Published private(set) var profileWarning: String?
    @Published private(set) var profilesReadOnly = false
    private var originalProfileData: Data?
    private var originalActiveID: String?
    private var archiveURL: URL {
        URL(fileURLWithPath: codexDataDir).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ProfileBackups/profiles.json")
    }

    private let defaults = UserDefaults.standard
    private let profilesKey = "ck.profiles"
    private let activeProfileKey = "ck.activeProfileId"
    private let legacyCodexActiveProfileKey = "ck.codexActiveProfileId"
    private let proxyPortKey = "ck.proxyPort"
    private let codexProxyPortKey = "ck.codexProxyPort"
    private let splitUICheckDefaultsDomain = "com.local.ClaudeDual.SplitUICheck"
    private let splitUICheckMigrationKey = "ck.didMigrateSplitUICheckProfiles"
    private let legacyDefaultsDomains = [
        "com.local.ClaudeDual",
        "com.claudedual.app",
        "ClaudeDual",
        "com.saibogoo.claude-kimi"
    ]

    init() {
        NSLog("[CD] Manager init start")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        dataDir = "\(home)/Library/Application Support/ClaudeDual-3p"
        legacyDataDir = "\(home)/Library/Application Support/Claude-Kimi-3p"
        configDir = "\(dataDir)/configLibrary"
        codexDataDir = "\(home)/Library/Application Support/ClaudeDual/CodexInstances/default"
        codexHomeDir = "\(home)/Library/Application Support/ClaudeDual/CodexInstances/default/codex-home"
        codexUserDataDir = "\(home)/Library/Application Support/ClaudeDual/CodexInstances/default/electron-data"

        let storedProxyPort = defaults.integer(forKey: proxyPortKey)
        let storedCodexProxyPort = defaults.integer(forKey: codexProxyPortKey)
        proxyPort = storedProxyPort == 0 ? 3456 : storedProxyPort
        codexProxyPort = storedCodexProxyPort == 0 ? 3460 : storedCodexProxyPort

        loadProfiles()
        migrateLegacyDataIfNeeded()
        NSLog("[CD] Manager init: profiles loaded, count=\(profiles.count)")

        // Defer heavy I/O to background to avoid blocking UI init
        DispatchQueue.global(qos: .userInitiated).async {
            let installed = self.claudeAppPath() != nil
            let codexInstalled = self.codexAppPath() != nil
            let configFile = "\(self.configDir)/\(self.configId).json"
            let configured = FileManager.default.fileExists(atPath: configFile)
            let codexConfigured = FileManager.default.fileExists(atPath: "\(self.codexHomeDir)/config.toml")
            let developerModeEnabled = self.detectDeveloperModeEnabled()
            DispatchQueue.main.async {
                self.isClaudeInstalled = installed
                self.isCodexInstalled = codexInstalled
                self.isConfigured = configured
                self.isCodexConfigured = codexConfigured
                self.isDeveloperModeEnabled = developerModeEnabled
                NSLog("[CD] Manager init: async status updated, installed=\(installed), configured=\(configured), developerMode=\(developerModeEnabled)")
            }
            self.checkRunningInstance()
            self.checkProxyRunning()
            self.checkCodexRunningInstance()
            self.checkCodexProxyRunning()
        }
    }

    private func migrateLegacyDataIfNeeded() {
        guard !FileManager.default.fileExists(atPath: dataDir),
              FileManager.default.fileExists(atPath: legacyDataDir) else {
            return
        }

        do {
            try FileManager.default.copyItem(atPath: legacyDataDir, toPath: dataDir)
            addLog("📦 已迁移旧数据目录", type: .info)
        } catch {
            addLog("⚠️ 迁移旧数据目录失败: \(error.localizedDescription)", type: .warning)
        }
    }

    // MARK: - Profile Management

    private func loadProfiles() {
        let first = loadProfilesFromDefaults(defaults)
        let damaged = defaults.object(forKey: profilesKey) != nil && first == nil
        let fm = FileManager.default
        let archive = try? ProfileArchive.read(archiveURL)
        let brokenArchive = archive == nil && fm.fileExists(atPath: archiveURL.path)
        let history = ProfileArchive.history(archiveURL.deletingLastPathComponent())
        let recovery = archive ?? history.lazy.compactMap { try? ProfileArchive.read($0) }.first
        let missing = first.map { isPlaceholderProfiles($0.profiles) } ?? true
        let useRecovery = missing && recovery.map { !isPlaceholderProfiles($0.profiles) } == true
        let split = UserDefaults(suiteName: splitUICheckDefaultsDomain)
        let invalidSplit = !defaults.bool(forKey: splitUICheckMigrationKey) &&
            split?.object(forKey: profilesKey) != nil && split.flatMap(loadProfilesFromDefaults) == nil
        if damaged || brokenArchive || invalidSplit || (archive == nil && !history.isEmpty) {
            profilesReadOnly = true
            profileWarning = "配置读取异常，已切换为只读并保留原文件。请从备份恢复后重新启动。"
        }
        if !profilesReadOnly && !useRecovery { migrateSplitUICheckProfilesIfNeeded() }
        originalProfileData = defaults.data(forKey: profilesKey)
        originalActiveID = defaults.string(forKey: activeProfileKey)
        let loaded = loadProfilesFromDefaults(defaults)
        let legacyLoaded = bestLegacyProfiles()
        var selected = shouldPreferLegacyProfiles(current: loaded?.profiles, legacy: legacyLoaded?.profiles) ? legacyLoaded : loaded
        if useRecovery, let recovery {
            selected = (recovery.profiles, recovery.active, nil)
            if !profilesReadOnly { profileWarning = "已从本地备份加载配置，保存修改后同步至偏好设置。" }
        } else if damaged {
            let rows = ProfileArchive.salvage(originalProfileData)
            if !rows.isEmpty { selected = (rows, originalActiveID.flatMap(UUID.init(uuidString:)), nil) }
        }

        if let selected = selected {
            profiles = selected.profiles
            activeProfileId = selected.activeProfileId
            if let port = selected.proxyPort, port > 1024 && port < 65535 {
                proxyPort = port
            }
        } else {
            profiles = profilesReadOnly ? [] : [ConfigProfile.makeDefault()]
        }

        normalizeProfiles()

        if activeProfileId == nil || !profiles.contains(where: { $0.id == activeProfileId }) {
            if let legacyCodexId = defaults.string(forKey: legacyCodexActiveProfileKey).flatMap(UUID.init(uuidString:)),
               profiles.contains(where: { $0.id == legacyCodexId }) {
                activeProfileId = legacyCodexId
            } else {
                activeProfileId = profiles.first?.id
            }
        }

        // Ordinary launches must never rewrite the source, including a failed decode.
        if !profilesReadOnly && !fm.fileExists(atPath: archiveURL.path) && !isPlaceholderProfiles(profiles) {
            do { try ProfileArchive(profiles, active: activeProfileId).write(to: archiveURL) }
            catch { profileWarning = "未能创建配置备份，请检查磁盘空间和权限。" }
        }
    }

    // Some earlier ClaudexDual builds were launched with an isolated bundle
    // identifier for split-UI checks. UserDefaults.standard then stored the
    // real profiles under that identifier's domain. Merge that one-time store
    // into the canonical bundle domain before loading, preserving profile IDs
    // (and therefore their Keychain API keys) and the prior active selection.
    private func migrateSplitUICheckProfilesIfNeeded() {
        guard !defaults.bool(forKey: splitUICheckMigrationKey),
              let legacyStore = UserDefaults(suiteName: splitUICheckDefaultsDomain),
              let legacy = loadProfilesFromDefaults(legacyStore) else {
            return
        }

        let current = loadProfilesFromDefaults(defaults)
        var merged = legacy.profiles
        for profile in current?.profiles ?? [] {
            if let index = merged.firstIndex(where: { $0.id == profile.id }) {
                // Keep edits made in the canonical store if the profile exists
                // in both domains; use the legacy order for the visible list.
                merged[index] = profile
            } else {
                merged.append(profile)
            }
        }

        guard let data = try? JSONEncoder().encode(merged), !merged.isEmpty else {
            return
        }
        let validLegacyActiveId = legacy.activeProfileId.flatMap { id in
            merged.contains(where: { $0.id == id }) ? id : nil
        }
        let validCurrentActiveId = current?.activeProfileId.flatMap { id in
            merged.contains(where: { $0.id == id }) ? id : nil
        }
        let activeId = validLegacyActiveId ?? validCurrentActiveId ?? merged.first?.id
        do {
            if let current, !FileManager.default.fileExists(atPath: archiveURL.path) {
                try ProfileArchive(current.profiles, active: current.activeProfileId).write(to: archiveURL)
            }
            try ProfileArchive(merged, active: activeId).write(to: archiveURL)
        } catch {
            profilesReadOnly = true
            profileWarning = "无法备份迁移前的配置，已停止迁移并保留原始数据。"
            return
        }
        defaults.set(data, forKey: profilesKey)
        defaults.set(activeId?.uuidString, forKey: activeProfileKey)

        if let port = legacy.proxyPort, port > 1024 && port < 65535 {
            defaults.set(port, forKey: proxyPortKey)
        }
        let legacyCodexPort = legacyStore.integer(forKey: codexProxyPortKey)
        if legacyCodexPort > 1024 && legacyCodexPort < 65535 {
            defaults.set(legacyCodexPort, forKey: codexProxyPortKey)
        }

        defaults.set(true, forKey: splitUICheckMigrationKey)
        NSLog("[CD] Migrated %d profiles from split-UI preferences", merged.count)
    }

    private func loadProfilesFromDefaults(_ store: UserDefaults) -> (profiles: [ConfigProfile], activeProfileId: UUID?, proxyPort: Int?)? {
        guard let data = store.data(forKey: profilesKey),
              let decoded = try? JSONDecoder().decode([ConfigProfile].self, from: data),
              ProfileArchive.valid(decoded) else {
            return nil
        }

        var activeId: UUID?
        if let activeIdString = store.string(forKey: activeProfileKey),
           let id = UUID(uuidString: activeIdString),
           decoded.contains(where: { $0.id == id }) {
            activeId = id
        }

        let port = store.integer(forKey: proxyPortKey)
        return (decoded, activeId, port == 0 ? nil : port)
    }

    private func bestLegacyProfiles() -> (profiles: [ConfigProfile], activeProfileId: UUID?, proxyPort: Int?)? {
        var best: (profiles: [ConfigProfile], activeProfileId: UUID?, proxyPort: Int?)?
        var bestScore = -1

        for domain in legacyDefaultsDomains {
            guard let store = UserDefaults(suiteName: domain),
                  let loaded = loadProfilesFromDefaults(store) else {
                continue
            }

            let score = profileRecoveryScore(loaded.profiles)
            if score > bestScore {
                best = loaded
                bestScore = score
            }
        }

        return best
    }

    private func shouldPreferLegacyProfiles(current: [ConfigProfile]?, legacy: [ConfigProfile]?) -> Bool {
        guard let legacy = legacy else { return false }
        guard let current = current else { return true }

        return isPlaceholderProfiles(current) && profileRecoveryScore(legacy) > profileRecoveryScore(current)
    }

    private func isPlaceholderProfiles(_ candidate: [ConfigProfile]) -> Bool {
        guard candidate.count == 1, let profile = candidate.first else { return false }
        let template = ConfigProfile.makeDefault()
        return profile.name == template.name &&
            profile.effectiveClaudeApiBaseUrl == template.effectiveClaudeApiBaseUrl &&
            profile.effectiveCodexApiBaseUrl == template.effectiveCodexApiBaseUrl &&
            profile.effectiveProxyMode == template.effectiveProxyMode &&
            profile.effectiveCodexModelCatalog.allSatisfy { $0.requestModel == ConfigProfile.defaultUpstreamModel } &&
            profile.effectiveModelMappings.allSatisfy { $0.requestModel == ConfigProfile.defaultUpstreamModel } &&
            profile.effectiveApiKey.isEmpty &&
            profile.effectiveUpstreamModel == ConfigProfile.defaultUpstreamModel
    }

    private func profileRecoveryScore(_ candidate: [ConfigProfile]) -> Int {
        candidate.reduce(0) { score, profile in
            var value = 1
            // Profile recovery runs during app startup.  Keychain access here
            // used to generate several authorization prompts before a user
            // even requested a launch.
            if !profile.effectiveApiKey.isEmpty { value += 4 }
            if profile.effectiveUpstreamModel != ConfigProfile.defaultUpstreamModel { value += 2 }
            if profile.isCcSwitchMode { value += 1 }
            return score + value
        }
    }

    private func normalizeProfiles() {
        profiles = profiles.map { profile in
            var normalized = profile
            normalized.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.apiBaseUrl = profile.effectiveApiBaseUrl
            if let url = profile.claudeApiBaseUrl {
                normalized.claudeApiBaseUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let url = profile.codexApiBaseUrl {
                normalized.codexApiBaseUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Do not migrate legacy values into Keychain while loading the
            // app.  The migration is performed when the user saves that
            // profile, avoiding unsolicited Keychain prompts at startup.
            normalized.apiKey = profile.effectiveApiKey
            normalized.modelName = profile.effectiveUpstreamModel
            normalized.modelMappingNames = profile.effectiveModelMappingNames.joined(separator: ", ")
            normalized.modelMappings = profile.effectiveModelMappings
            normalized.codexDisplayName = profile.effectiveCodexDisplayName
            normalized.codexRequestModel = profile.effectiveCodexRequestModel
            normalized.codexExtraMappings = profile.effectiveCodexExtraMappings.isEmpty ? nil : profile.effectiveCodexExtraMappings
            normalized.codexModelCatalog = profile.effectiveCodexModelCatalog
            normalized.allowedHosts = profile.allowedHosts.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.client = nil
            if let url = profile.ccSwitchUrl {
                normalized.ccSwitchUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return normalized
        }
    }

    private func canChangeProfiles() -> Bool {
        guard !profilesReadOnly else { return false }
        guard defaults.data(forKey: profilesKey) == originalProfileData,
              defaults.string(forKey: activeProfileKey) == originalActiveID else {
            profilesReadOnly = true
            profileWarning = "其他窗口或版本已修改配置。请重新启动后再编辑，避免覆盖新数据。"
            return false
        }
        return true
    }

    @discardableResult
    private func saveProfilesToDefaults() -> Bool {
        guard canChangeProfiles() else { return false }
        do {
            let data = try JSONEncoder().encode(profiles)
            try ProfileArchive(profiles, active: activeProfileId).write(to: archiveURL)
            defaults.set(data, forKey: profilesKey)
            defaults.set(activeProfileId?.uuidString, forKey: activeProfileKey)
            originalProfileData = data
            originalActiveID = activeProfileId?.uuidString
            profileWarning = nil
            return true
        } catch {
            profilesReadOnly = true
            profileWarning = "配置备份或保存失败，未覆盖偏好设置。请检查磁盘权限和空间后重新启动。"
            return false
        }
    }

    func addProfile(name: String, apiBaseUrl: String, apiKey: String, authScheme: String, modelName: String, allowedHosts: String, proxyMode: String? = nil, ccSwitchUrl: String? = nil, claudeApiBaseUrl: String? = nil, codexApiBaseUrl: String? = nil, modelMappingNames: String? = nil, modelMappings: [ModelMapping]? = nil, codexDisplayName: String? = nil, codexRequestModel: String? = nil, codexExtraMappings: [CodexModelMapping]? = nil, codexModelCatalog: [CodexCatalogModel]? = nil) -> ConfigProfile? {
        guard canChangeProfiles() else { return nil }
        var profile = ConfigProfile(
            id: UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            apiBaseUrl: apiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            authScheme: authScheme,
            modelName: modelName.trimmingCharacters(in: .whitespacesAndNewlines),
            modelMappingNames: modelMappingNames?.trimmingCharacters(in: .whitespacesAndNewlines),
            modelMappings: modelMappings,
            codexDisplayName: codexDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
            codexRequestModel: codexRequestModel?.trimmingCharacters(in: .whitespacesAndNewlines),
            codexExtraMappings: codexExtraMappings,
            codexModelCatalog: codexModelCatalog,
            allowedHosts: allowedHosts.trimmingCharacters(in: .whitespacesAndNewlines),
            proxyMode: proxyMode ?? "localProxy",
            ccSwitchUrl: ccSwitchUrl,
            claudeApiBaseUrl: claudeApiBaseUrl,
            codexApiBaseUrl: codexApiBaseUrl,
            client: nil
        )
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard storeProfileApiKey(apiKey, profileId: profile.id) else {
                profileWarning = "钥匙串写入失败，未创建配置。"
                return nil
            }
            profile.apiKey = ""
        }
        profiles.append(profile)
        guard saveProfilesToDefaults() else { return nil }
        addLog("➕ 已添加配置: \(name)", type: .info)
        return profile
    }

    func updateProfile(id: UUID, name: String, apiBaseUrl: String, apiKey: String, authScheme: String, modelName: String, allowedHosts: String, proxyMode: String?, ccSwitchUrl: String?, claudeApiBaseUrl: String? = nil, codexApiBaseUrl: String? = nil, modelMappingNames: String? = nil, modelMappings: [ModelMapping]? = nil, codexDisplayName: String? = nil, codexRequestModel: String? = nil, codexExtraMappings: [CodexModelMapping]? = nil, codexModelCatalog: [CodexCatalogModel]? = nil) {
        guard canChangeProfiles() else { return }
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let previous = profiles[index]
        profiles[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].apiBaseUrl = apiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].authScheme = authScheme
        profiles[index].modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].modelMappingNames = modelMappingNames?.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].modelMappings = modelMappings
        profiles[index].codexDisplayName = codexDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].codexRequestModel = codexRequestModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].codexExtraMappings = codexExtraMappings
        profiles[index].codexModelCatalog = codexModelCatalog
        profiles[index].allowedHosts = allowedHosts.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].proxyMode = proxyMode
        profiles[index].ccSwitchUrl = ccSwitchUrl
        profiles[index].claudeApiBaseUrl = claudeApiBaseUrl
        profiles[index].codexApiBaseUrl = codexApiBaseUrl
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard storeProfileApiKey(apiKey, profileId: id) else {
                profiles[index] = previous
                profileWarning = "钥匙串写入失败，未保存更改。"
                return
            }
            profiles[index].apiKey = ""
        }
        guard saveProfilesToDefaults() else { return }

        if sharedActiveProfileId == id { applySelectedProfile() }
        addLog("✅ 已更新配置: \(name)", type: .success)
    }

    func deleteProfile(id: UUID) {
        guard canChangeProfiles() else { return }
        guard profiles.count > 1 else {
            addLog("⚠️ 至少需要保留一个配置", type: .warning)
            return
        }
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let name = profiles[index].name
        profiles.remove(at: index)
        profileApiKeyCache.removeValue(forKey: id)
        attemptedKeychainLookups.remove(id)
        let wasActive = sharedActiveProfileId == id
        if wasActive { activeProfileId = profiles.first?.id }
        guard saveProfilesToDefaults() else { return }
        deleteProfileApiKey(profileId: id)
        if wasActive { applySelectedProfile() }

        addLog("🗑 已删除配置: \(name)", type: .info)
    }

    func activateProfile(id: UUID) {
        guard activeProfileId != id, canChangeProfiles(),
              profiles.contains(where: { $0.id == id }) else { return }
        let previous = activeProfileId
        activeProfileId = id
        guard saveProfilesToDefaults() else {
            activeProfileId = previous
            return
        }
        applySelectedProfile()
    }

    var selectedNeedsProfileRestart: Bool {
        selectedIsInstanceRunning && defaults.bool(forKey: "ck.pendingProfile.\(selectedClient.rawValue)")
    }

    private func applySelectedProfile() {
        var failed: [String] = []
        for client in ManagedClient.allCases {
            defaults.set(true, forKey: "ck.pendingProfile.\(client.rawValue)")
            let busy = client == .claude
                ? isInstanceRunning || isInstanceStarting || isInstanceStopping
                : isCodexInstanceRunning || isCodexInstanceStarting || isCodexInstanceStopping
            if !busy && !saveConfigToDisk(for: client) { failed.append(client.title) }
        }
        if !failed.isEmpty {
            profileWarning = "已保存所选配置，\(failed.joined(separator: "、")) 的启动文件写入失败。请查看日志。"
        }
    }

    func duplicateProfile(id: UUID) {
        guard canChangeProfiles() else { return }
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        var copy = profile
        copy.id = UUID()
        copy.name = profile.name + " 副本"
        guard storeProfileApiKey(apiKey(for: profile), profileId: copy.id) else {
            profileWarning = "钥匙串写入失败，未复制配置。"
            return
        }
        copy.apiKey = ""
        profiles.append(copy)
        guard saveProfilesToDefaults() else { return }
        addLog("📋 已复制配置: \(profile.name)", type: .info)
    }

    private func profileKeychainService(profileId: UUID) -> String {
        // Keep the original service prefix so keys created by earlier builds remain available.
        "ClaudeDual.Codex.\(profileId.uuidString)"
    }

    func apiKey(for profile: ConfigProfile) -> String {
        if let cached = profileApiKeyCache[profile.id] {
            return cached
        }
        if attemptedKeychainLookups.contains(profile.id) {
            return profile.effectiveApiKey
        }
        attemptedKeychainLookups.insert(profile.id)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: profileKeychainService(profileId: profile.id),
            kSecAttrAccount as String: "api-key",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let value = String(data: data, encoding: .utf8) {
            profileApiKeyCache[profile.id] = value
            return value
        }
        let fallback = profile.effectiveApiKey
        profileApiKeyCache[profile.id] = fallback
        return fallback
    }

    @discardableResult
    private func storeProfileApiKey(_ value: String, profileId: UUID) -> Bool {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return true }
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: profileKeychainService(profileId: profileId),
            kSecAttrAccount as String: "api-key"
        ]
        let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(lookup as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = lookup
            item[kSecValueData as String] = Data(key.utf8)
            let stored = SecItemAdd(item as CFDictionary, nil) == errSecSuccess
            if stored {
                profileApiKeyCache[profileId] = key
                attemptedKeychainLookups.insert(profileId)
            }
            return stored
        }
        let stored = status == errSecSuccess
        if stored {
            profileApiKeyCache[profileId] = key
            attemptedKeychainLookups.insert(profileId)
        }
        return stored
    }

    private func deleteProfileApiKey(profileId: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: profileKeychainService(profileId: profileId),
            kSecAttrAccount as String: "api-key"
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Proxy Management

    func startProxy(for client: ManagedClient? = nil) -> Bool {
        let targetClient = client ?? selectedClient
        if targetClient == .codex {
            return startCodexProxy()
        }
        guard let profile = activeProfile else {
            addLog("⚠️ 没有激活的配置", type: .warning)
            return false
        }

        // Stop existing proxy first
        if isProxyRunning {
            stopClaudeProxy()
        }
        cleanupStaleProxyProcesses()

        // Check Python3 availability
        guard isPython3Available() else {
            addLog("⚠️ 未检测到 Python3，将直接使用真实 API 地址（模型映射不可用）", type: .warning)
            return false
        }

        // Check port availability
        if !isPortAvailable(proxyPort) {
            addLog("⚠️ 端口 \(proxyPort) 已被占用，尝试查找可用端口...", type: .warning)
            if let newPort = findAvailablePort(startingFrom: proxyPort + 1) {
                proxyPort = newPort
                defaults.set(proxyPort, forKey: proxyPortKey)
                addLog("✅ 已切换到可用端口: \(proxyPort)", type: .success)
            } else {
                addLog("❌ 无法找到可用端口", type: .error)
                return false
            }
        }

        // Write proxy config
        let tempDir = FileManager.default.temporaryDirectory.path
        proxyConfigPath = "\(tempDir)/claude-dual-proxy-config-\(configId).json"
        proxyScriptPath = "\(tempDir)/claude-dual-proxy-script-\(configId).py"

        var proxyConfig: [String: Any] = [
            "port": proxyPort,
            "target_url": profile.effectiveClaudeApiBaseUrl,
            "auth_scheme": profile.effectiveAuthScheme,
            "model_name": profile.effectiveFallbackModel,
            "model_names": profile.effectiveModelMappingNames,
            "default_model_names": ConfigProfile.aliasCatalog.map(\.current),
            "model_mappings": profile.effectiveModelMappingTargets,
            "reasoning_effort_overrides": profile.reasoningEffortOverrides,
            "one_million_models": profile.effectiveOneMillionModels
        ]
        if let override = profile.fallbackReasoningEffortOverride {
            proxyConfig["fallback_reasoning_effort"] = override
        }
        let proxyApiKey = apiKey(for: profile)
        if !proxyApiKey.isEmpty {
            proxyConfig["api_key_env"] = proxyAPIKeyEnvironment
        }

        guard let scriptContent = loadProxyScript() else {
            addLog("❌ 无法加载代理脚本文件", type: .error)
            return false
        }

        do {
            let configData = try JSONSerialization.data(withJSONObject: proxyConfig, options: .prettyPrinted)
            try configData.write(to: URL(fileURLWithPath: proxyConfigPath!))
            try scriptContent.write(toFile: proxyScriptPath!, atomically: true, encoding: .utf8)
        } catch {
            addLog("❌ 写入代理文件失败: \(error.localizedDescription)", type: .error)
            return false
        }

        // Start proxy process
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [proxyScriptPath!, proxyConfigPath!]
        task.environment = ProcessInfo.processInfo.environment.merging(
            proxyApiKey.isEmpty ? [:] : [proxyAPIKeyEnvironment: proxyApiKey],
            uniquingKeysWith: { _, new in new }
        )
        // Unread pipes can fill up and block proxy workers after repeated disconnects.
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            proxyProcess = task
            isProxyRunning = true
            addLog("🔄 代理服务器启动中 (端口: \(proxyPort))...", type: .info)

            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if self.isProxyRunning {
                    self.addLog("✅ 代理服务器已就绪 (端口: \(self.proxyPort))", type: .success)
                }
            }
            return true
        } catch {
            addLog("❌ 代理启动失败: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    func stopProxy() {
        if selectedClient == .codex {
            stopCodexProxy()
            return
        }
        stopClaudeProxy()
    }

    private func stopClaudeProxy(logEvent: Bool = true) {
        if let process = proxyProcess, process.isRunning {
            process.terminate()
            // Give it a moment to terminate gracefully
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                if process.isRunning {
                    process.terminate()
                }
            }
        }
        proxyProcess = nil
        isProxyRunning = false
        if logEvent {
            addLog("⏹ 代理服务器已停止", type: .info, client: .claude)
        }
    }

    private func startCodexProxy() -> Bool {
        guard let profile = activeProfile else {
            addLog("⚠️ 没有激活的 Codex 配置", type: .warning, client: .codex)
            return false
        }

        stopCodexProxy(logEvent: false)
        cleanupCodexProxyProcesses()

        guard isPython3Available() else {
            addLog("❌ 未检测到 Python3，无法启动 Codex 本地代理", type: .error, client: .codex)
            return false
        }

        if !isPortAvailable(codexProxyPort) {
            guard let newPort = findAvailablePort(startingFrom: codexProxyPort + 1) else {
                addLog("❌ 无法为 Codex 找到可用代理端口", type: .error, client: .codex)
                return false
            }
            codexProxyPort = newPort
            defaults.set(newPort, forKey: codexProxyPortKey)
            addLog("✅ Codex 已切换到可用端口: \(newPort)", type: .success, client: .codex)
        }

        let tempDir = FileManager.default.temporaryDirectory.path
        let suffix = profile.id.uuidString
        codexProxyConfigPath = "\(tempDir)/claude-dual-codex-proxy-config-\(suffix).json"
        codexProxyScriptPath = "\(tempDir)/claude-dual-codex-proxy-script-\(suffix).py"
        var proxyConfig: [String: Any] = [
            "port": codexProxyPort,
            "target_url": profile.effectiveCodexApiBaseUrl,
            "auth_scheme": profile.effectiveAuthScheme,
            "model_name": profile.effectiveCodexClientModel,
            "model_names": profile.effectiveCodexModelNames,
            "model_mappings": profile.effectiveCodexModelMappingTargets,
            "one_million_models": []
        ]
        let proxyApiKey = apiKey(for: profile)
        if !proxyApiKey.isEmpty {
            proxyConfig["api_key_env"] = proxyAPIKeyEnvironment
        }

        guard let scriptContent = loadProxyScript(),
              let configPath = codexProxyConfigPath,
              let scriptPath = codexProxyScriptPath else {
            addLog("❌ 无法准备 Codex 代理文件", type: .error, client: .codex)
            return false
        }

        do {
            let configData = try JSONSerialization.data(withJSONObject: proxyConfig, options: .prettyPrinted)
            try configData.write(to: URL(fileURLWithPath: configPath), options: .atomic)
            try scriptContent.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        } catch {
            addLog("❌ 写入 Codex 代理文件失败: \(error.localizedDescription)", type: .error, client: .codex)
            return false
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [scriptPath, configPath]
        task.environment = ProcessInfo.processInfo.environment.merging(
            proxyApiKey.isEmpty ? [:] : [proxyAPIKeyEnvironment: proxyApiKey],
            uniquingKeysWith: { _, new in new }
        )
        // Unread pipes can fill up and block proxy workers after repeated disconnects.
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            codexProxyProcess = task
            isCodexProxyRunning = true
            addLog("🔄 Codex 代理服务器启动中 (端口: \(codexProxyPort))...", type: .info, client: .codex)
            return true
        } catch {
            addLog("❌ Codex 代理启动失败: \(error.localizedDescription)", type: .error, client: .codex)
            return false
        }
    }

    private func stopCodexProxy(logEvent: Bool = true) {
        if let process = codexProxyProcess, process.isRunning {
            process.terminate()
        }
        codexProxyProcess = nil
        isCodexProxyRunning = false
        if logEvent {
            addLog("⏹ Codex 代理服务器已停止", type: .info, client: .codex)
        }
    }

    private func cleanupCodexProxyProcesses() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", "claude-dual-codex-proxy-script-"]
        task.standardOutput = Pipe()
        task.standardError = Pipe()
        try? task.run()
        task.waitUntilExit()
        usleep(200_000)
    }

    private func cleanupStaleProxyProcesses() {
        let pattern = "claude-dual-proxy-script-\(configId).py"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", pattern]
        task.standardOutput = Pipe()
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return
        }
        usleep(200_000)
    }

    private func isPython3Available() -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        task.arguments = ["python3"]
        task.standardOutput = Pipe()
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return FileManager.default.fileExists(atPath: "/usr/bin/python3")
        }
    }

    private func isPortAvailable(_ port: Int) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bindResult == 0
    }

    private func isProxyPortReachable(_ port: Int) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private func findAvailablePort(startingFrom port: Int) -> Int? {
        for p in port..<(port + 100) {
            if isPortAvailable(p) { return p }
        }
        return nil
    }

    private func loadProxyScript() -> String? {
        // Try loading from app bundle first
        if let bundlePath = Bundle.main.path(forResource: "proxy_server", ofType: "py") {
            return try? String(contentsOfFile: bundlePath, encoding: .utf8)
        }
        // Fallback: look in Resources/ relative to executable (for development)
        let executableDir = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
        let localPath = Bundle.main.bundleURL.appendingPathComponent("Resources/proxy_server.py")
        if let script = try? String(contentsOf: localPath, encoding: .utf8) { return script }
        let devPath = (executableDir as NSString).appendingPathComponent("../Resources/proxy_server.py")
        return try? String(contentsOfFile: devPath, encoding: .utf8)
    }

    // MARK: - Config Persistence

    @discardableResult
    func saveConfigToDisk(for client: ManagedClient? = nil) -> Bool {
        guard canChangeProfiles() else { return false }
        let targetClient = client ?? selectedClient
        if targetClient == .codex {
            return saveCodexConfigToDisk()
        }
        guard let profile = activeProfile(for: .claude) else {
            addLog("⚠️ 没有激活的 Claude 配置", type: .warning, client: .claude)
            return false
        }

        do {
            try FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            addLog("❌ 创建目录失败: \(error.localizedDescription)", type: .error)
            return false
        }

        let hosts = profile.allowedHosts.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // Determine gateway URL based on proxy mode
        let gatewayUrl: String
        let gatewayApiKey: String
        let gatewayAuthScheme: String
        if profile.isCcSwitchMode {
            // CC-Switch mode: point directly to CC-Switch gateway
            gatewayUrl = profile.effectiveCcSwitchUrl
            gatewayApiKey = "sk-cc-switch"
            gatewayAuthScheme = "bearer"
        } else if profile.isDirectMode {
            gatewayUrl = profile.effectiveClaudeApiBaseUrl
            gatewayApiKey = apiKey(for: profile)
            gatewayAuthScheme = profile.effectiveAuthScheme
        } else {
            // Local proxy mode: always point to the built-in proxy so model mapping is applied.
            gatewayUrl = "http://127.0.0.1:\(proxyPort)/"
            gatewayApiKey = localProxyApiKey
            gatewayAuthScheme = "bearer"
        }

        let configObject: [String: Any] = [
            "coworkEgressAllowedHosts": hosts,
            "inferenceProvider": "gateway",
            "inferenceGatewayBaseUrl": gatewayUrl,
            "inferenceGatewayApiKey": gatewayApiKey,
            "inferenceGatewayAuthScheme": gatewayAuthScheme,
            "inferenceModels": profile.effectiveClaudeClientModelNames
        ]

        let configContent: String
        do {
            let data = try JSONSerialization.data(withJSONObject: configObject, options: .prettyPrinted)
            configContent = String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            addLog("❌ 生成配置失败: \(error.localizedDescription)", type: .error)
            return false
        }

        let configPath = "\(configDir)/\(configId).json"
        do {
            try configContent.write(toFile: configPath, atomically: true, encoding: .utf8)
        } catch {
            addLog("❌ 写入配置失败: \(error.localizedDescription)", type: .error)
            return false
        }

        let metaContent = """
        {
          "appliedId": "\(configId)",
          "entries": [
            {"id": "\(configId)", "name": "Default"}
          ]
        }
        """
        let metaPath = "\(configDir)/_meta.json"
        do {
            try metaContent.write(toFile: metaPath, atomically: true, encoding: .utf8)
        } catch {
            addLog("❌ 写入元数据失败: \(error.localizedDescription)", type: .error)
            return false
        }

        addLog("✅ 配置已保存到磁盘", type: .success)
        isConfigured = true
        return true
    }

    private func tomlString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private func codexCatalogTemplate() -> [String: Any]? {
        if let cachedCodexCatalogTemplate { return cachedCodexCatalogTemplate }
        let appPaths = ["/Applications/ChatGPT.app", "/Applications/Codex.app"]
            .filter { usableApplicationPath($0) != nil }
        let candidates = appPaths.flatMap { appPath in
            [
                "\(appPath)/Contents/Resources/codex-cli/bin/codex",
                "\(appPath)/Contents/Resources/codex"
            ]
        }
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["debug", "models", "--bundled"]
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = codexHomeDir
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = object["models"] as? [[String: Any]],
                  let template = models.first else {
                return nil
            }
            cachedCodexCatalogTemplate = template
            return template
        } catch {
            return nil
        }
    }

    private func writeCodexModelCatalog(for profile: ConfigProfile) -> String? {
        guard let template = codexCatalogTemplate() else {
            addLog("❌ 无法读取 Codex 自带模型目录模板，未写入 Codex 配置", type: .error, client: .codex)
            return nil
        }
        let catalogModels = profile.effectiveCodexModelCatalog.filter {
            !$0.displayName.isEmpty && !$0.requestModel.isEmpty
        }
        guard !catalogModels.isEmpty else {
            addLog("❌ Codex 模型目录至少需要一条填写了菜单显示名和实际请求模型的记录", type: .error, client: .codex)
            return nil
        }
        let entries = catalogModels.enumerated().map { index, model -> [String: Any] in
            var entry = template
            entry.removeValue(forKey: "model_messages")
            entry["slug"] = model.requestModel
            entry["display_name"] = model.displayName
            entry["description"] = model.requestModel
            entry["base_instructions"] = "You are Codex, a coding agent. You and the user share the same workspace and collaborate to achieve the user's goals."
            entry["priority"] = index + 1
            entry["availability_nux"] = NSNull()
            entry["upgrade"] = NSNull()
            entry["additional_speed_tiers"] = []
            entry["service_tiers"] = []
            return entry
        }
        do {
            let data = try JSONSerialization.data(
                withJSONObject: ["models": entries],
                options: [.prettyPrinted, .sortedKeys]
            )
            let path = URL(fileURLWithPath: codexHomeDir).appendingPathComponent("model-catalog.json")
            try data.write(to: path, options: .atomic)
            return path.path
        } catch {
            addLog("❌ 写入 Codex 模型目录失败: \(error.localizedDescription)", type: .error, client: .codex)
            return nil
        }
    }

    @discardableResult
    private func saveCodexConfigToDisk() -> Bool {
        guard let profile = activeProfile(for: .codex) else {
            addLog("⚠️ 没有激活的 Codex 配置", type: .warning, client: .codex)
            return false
        }

        do {
            try FileManager.default.createDirectory(atPath: codexHomeDir, withIntermediateDirectories: true, attributes: nil)
            try FileManager.default.createDirectory(atPath: codexUserDataDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            addLog("❌ 创建 Codex 隔离目录失败: \(error.localizedDescription)", type: .error, client: .codex)
            return false
        }

        guard let modelCatalogPath = writeCodexModelCatalog(for: profile) else { return false }

        let providerId = "claudedual_\(profile.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let baseURL: String
        if profile.isCcSwitchMode {
            baseURL = profile.effectiveCcSwitchUrl
        } else if profile.isDirectMode {
            baseURL = profile.effectiveCodexApiBaseUrl
        } else {
            baseURL = "http://127.0.0.1:\(codexProxyPort)/v1"
        }
        let clientModel = profile.effectiveCodexClientModel
        var lines = [
            "# Generated by ClaudexDual. This file belongs only to the isolated Codex instance.",
            "model = \"\(tomlString(clientModel))\"",
            "model_catalog_json = \"\(tomlString(modelCatalogPath))\"",
            "model_provider = \"\(providerId)\"",
            "cli_auth_credentials_store = \"file\"",
            "",
            "[model_providers.\(providerId)]",
            "name = \"ClaudexDual \(tomlString(profile.name))\"",
            "base_url = \"\(tomlString(baseURL))\"",
            "wire_api = \"responses\""
        ]
        // Codex receives a direct-mode key from the launch environment.  Do
        // not generate a `security find-generic-password` command: it would
        // make the isolated Codex process request Keychain access repeatedly.
        if profile.isDirectMode {
            lines.append(contentsOf: [
                "",
                "env_key = \"\(codexAPIKeyEnvironment)\""
            ])
        }

        let path = "\(codexHomeDir)/config.toml"
        // Keep the isolated client's own choice across config regeneration.
        if let existing = try? String(contentsOfFile: path, encoding: .utf8),
           let effort = CodexCatalogModel.clientEffortLine(in: existing) {
            lines.insert(effort, at: 2)
        }
        let content = lines.joined(separator: "\n") + "\n"
        do {
            try content.write(toFile: path, atomically: true, encoding: .utf8)
            isCodexConfigured = true
            addLog("✅ Codex 隔离配置已保存", type: .success, client: .codex)
            return true
        } catch {
            addLog("❌ 写入 Codex 配置失败: \(error.localizedDescription)", type: .error, client: .codex)
            return false
        }
    }

    func enableDeveloperMode() {
        guard canChangeProfiles() else { return }
        if selectedClient == .codex {
            guard !isCodexInstanceStarting && !isCodexInstanceStopping else {
                addLog("⚠️ Codex 操作进行中，请稍候", type: .warning, client: .codex)
                return
            }
            if saveCodexConfigToDisk() {
                addLog("✅ Codex 隔离环境已初始化", type: .success, client: .codex)
            }
            return
        }
        guard !isInstanceStarting && !isInstanceStopping else {
            addLog("⚠️ 操作进行中，请稍候", type: .warning)
            return
        }

        do {
            try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            addLog("❌ 创建数据目录失败: \(error.localizedDescription)", type: .error)
            return
        }

        guard saveConfigToDisk() else { return }
        guard writeDesktopConfig(deploymentMode: "3p") else { return }
        guard writeDeveloperSettings() else { return }
        writeBasicConfigIfNeeded()

        isDeveloperModeEnabled = true
        addLog("✅ 开发者模式已开启", type: .success)
    }

    private func detectDeveloperModeEnabled() -> Bool {
        let configFile = "\(configDir)/\(configId).json"
        let metaFile = "\(configDir)/_meta.json"
        guard FileManager.default.fileExists(atPath: configFile),
              FileManager.default.fileExists(atPath: metaFile) else {
            return false
        }

        let desktopConfigPath = "\(dataDir)/claude_desktop_config.json"
        guard let desktopConfig = readJSONDictionary(atPath: desktopConfigPath),
              desktopConfig["deploymentMode"] as? String == "3p" else {
            return false
        }

        return true
    }

    private func readJSONDictionary(atPath path: String) -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return nil
        }
        return dict
    }

    private func writeJSONDictionary(_ dict: [String: Any], toPath path: String) -> Bool {
        do {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true, attributes: nil)
            let data = try JSONSerialization.data(withJSONObject: dict, options: .prettyPrinted)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            addLog("❌ 写入 JSON 失败: \(error.localizedDescription)", type: .error)
            return false
        }
    }

    private func writeDesktopConfig(deploymentMode: String) -> Bool {
        let path = "\(dataDir)/claude_desktop_config.json"
        var config = readJSONDictionary(atPath: path) ?? [:]
        config["deploymentMode"] = deploymentMode
        if config["preferences"] == nil {
            config["preferences"] = [
                "sidebarMode": "task",
                "coworkWebSearchEnabled": true
            ]
        }
        return writeJSONDictionary(config, toPath: path)
    }

    private func writeDeveloperSettings() -> Bool {
        writeJSONDictionary(["allowDevTools": true], toPath: "\(dataDir)/developer_settings.json")
    }

    private func writeBasicConfigIfNeeded() {
        let path = "\(dataDir)/config.json"
        guard !FileManager.default.fileExists(atPath: path) else { return }
        _ = writeJSONDictionary([
            "locale": Locale.current.identifier,
            "userThemeMode": "system"
        ], toPath: path)
    }

    func resetToDefaults() {
        guard canChangeProfiles() else { return }
        let previous = profiles
        let profile = ConfigProfile.makeDefault()
        profiles = [profile]
        activeProfileId = profile.id
        guard saveProfilesToDefaults() else { return }
        stopClaudeProxy()
        stopCodexProxy()
        previous.forEach { deleteProfileApiKey(profileId: $0.id) }
        try? FileManager.default.removeItem(atPath: configDir)
        try? FileManager.default.removeItem(atPath: codexDataDir)
        proxyPort = 3456
        codexProxyPort = 3460
        defaults.set(proxyPort, forKey: proxyPortKey)
        defaults.set(codexProxyPort, forKey: codexProxyPortKey)
        _ = saveConfigToDisk(for: .claude)
        _ = saveConfigToDisk(for: .codex)
        addLog("🔄 已恢复默认配置", type: .info)
    }

    // MARK: - Status & Process Management

    func refreshStatus() {
        isClaudeInstalled = claudeAppPath() != nil
        isCodexInstalled = codexAppPath() != nil
        let configFile = "\(configDir)/\(configId).json"
        isConfigured = FileManager.default.fileExists(atPath: configFile)
        isCodexConfigured = FileManager.default.fileExists(atPath: "\(codexHomeDir)/config.toml")
        isDeveloperModeEnabled = detectDeveloperModeEnabled()
        DispatchQueue.global(qos: .background).async {
            self.checkRunningInstance()
            self.checkProxyRunning()
            self.checkCodexRunningInstance()
            self.checkCodexProxyRunning()
        }
    }

    func openSelectedDownloadPage() {
        NSWorkspace.shared.open(selectedClient == .claude ? claudeDownloadURL : codexDownloadURL)
    }

    private func usableApplicationPath(_ appPath: String) -> String? {
        let infoPath = "\(appPath)/Contents/Info.plist"
        guard let info = NSDictionary(contentsOfFile: infoPath),
              let executable = info["CFBundleExecutable"] as? String else {
            return nil
        }
        let executablePath = "\(appPath)/Contents/MacOS/\(executable)"
        return FileManager.default.isExecutableFile(atPath: executablePath) ? appPath : nil
    }

    private func claudeAppPath() -> String? {
        usableApplicationPath(claudeApp)
    }

    private func codexAppPath() -> String? {
        let candidates = ["/Applications/ChatGPT.app", "/Applications/Codex.app"]
        return candidates.first(where: { usableApplicationPath($0) != nil })
    }

    private func runningInstancePID() -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["-c", "ps aux | grep 'MacOS/Claude --user-data-dir=\(dataDir)' | grep -v grep | awk '{print $2}' | head -1"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        } catch {
            return ""
        }
    }

    func checkRunningInstance() {
        let pid = runningInstancePID()
        DispatchQueue.main.async {
            self.instancePID = pid
            self.isInstanceRunning = !pid.isEmpty
        }
    }

    private func runningCodexInstancePID() -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["-c", "ps aux | grep -- '--user-data-dir=\(codexUserDataDir)' | grep -v grep | awk '{print $2}' | head -1"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        } catch {
            return ""
        }
    }

    func checkCodexRunningInstance() {
        let pid = runningCodexInstancePID()
        DispatchQueue.main.async {
            self.codexInstancePID = pid
            self.isCodexInstanceRunning = !pid.isEmpty
        }
    }

    func checkProxyRunning() {
        let running: Bool
        if let process = proxyProcess {
            running = process.isRunning
        } else {
            running = false
        }
        // Must publish on main thread to avoid SwiftUI background-thread fault
        if Thread.isMainThread {
            if isProxyRunning != running {
                isProxyRunning = running
            }
        } else {
            DispatchQueue.main.async {
                if self.isProxyRunning != running {
                    self.isProxyRunning = running
                }
            }
        }
    }

    func checkCodexProxyRunning() {
        let running = codexProxyProcess?.isRunning == true
        DispatchQueue.main.async {
            self.isCodexProxyRunning = running
        }
    }

    func startInstance() {
        guard canChangeProfiles() else { return }
        if selectedClient == .codex {
            startCodexInstance()
            return
        }
        guard let _ = claudeAppPath() else {
            isClaudeInstalled = false
            addLog("❌ Claude Desktop 未安装或应用已损坏（缺少可执行文件）", type: .error)
            return
        }

        guard !isInstanceStarting && !isInstanceStopping else {
            addLog("⚠️ 操作进行中，请稍候", type: .warning)
            return
        }

        if isInstanceRunning {
            addLog("⚠️ 实例已在运行 (PID: \(instancePID))", type: .warning)
            return
        }

        guard isDeveloperModeEnabled else {
            addLog("⚠️ 请先开启开发者模式", type: .warning)
            return
        }

        isInstanceStarting = true

        guard let profile = activeProfile else {
            addLog("⚠️ 没有激活的配置", type: .warning)
            isInstanceStarting = false
            return
        }

        if profile.isCcSwitchMode || profile.isDirectMode {
            let modeName = profile.isCcSwitchMode ? "CC-Switch" : "直连"
            addLog("⏳ 正在启动 (\(modeName) 模式)...", type: .info)
            isProxyRunning = false
            guard saveConfigToDisk(for: .claude) else {
                isInstanceStarting = false
                return
            }
            launchClaudeInstance()
        } else {
            // Local proxy mode: start proxy first, then configure and launch
            addLog("⏳ 正在准备启动隔离实例...", type: .info)
            let proxyStarted = startProxy()

            // Small delay for proxy to be ready
            DispatchQueue.main.asyncAfter(deadline: .now() + (proxyStarted ? 1.5 : 0)) {
                if !proxyStarted || !self.isProxyPortReachable(self.proxyPort) {
                    self.isProxyRunning = false
                    self.isInstanceStarting = false
                    self.addLog("❌ 代理端口未监听，已取消启动。请先解决代理端口或 Python 环境问题。", type: .error)
                    return
                }
                guard self.activeProfile == profile, self.saveConfigToDisk(for: .claude) else {
                    self.stopClaudeProxy()
                    self.isInstanceStarting = false
                    self.addLog("配置已变更或写入失败，请重新启动 Claude。", type: .warning, client: .claude)
                    return
                }
                self.launchClaudeInstance()
            }
        }
    }

    private func launchClaudeInstance() {
        guard let appPath = claudeAppPath() else {
            isClaudeInstalled = false
            isInstanceStarting = false
            addLog("❌ Claude Desktop 未安装或应用已损坏（缺少可执行文件）", type: .error)
            return
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", "-a", appPath, "--args", "--user-data-dir=\(dataDir)"]
        let errorPipe = Pipe()
        task.standardOutput = Pipe()
        task.standardError = errorPipe
        task.terminationHandler = { [weak self] process in
            let detail = String(
                data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard process.terminationStatus != 0 else { return }
            DispatchQueue.main.async {
                self?.isInstanceStarting = false
                self?.addLog("❌ Claude 启动失败\(detail.isEmpty ? "" : ": \(detail)")", type: .error)
            }
        }
        do {
            try task.run()
            defaults.removeObject(forKey: "ck.pendingProfile.claude")
            addLog("🚀 正在启动隔离实例...", type: .info)
        } catch {
            addLog("❌ 启动失败: \(error.localizedDescription)", type: .error)
            isInstanceStarting = false
            return
        }

        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 3) {
            let pid = self.runningInstancePID()
            DispatchQueue.main.async {
                self.instancePID = pid
                self.isInstanceRunning = !pid.isEmpty
                self.isInstanceStarting = false
                if !pid.isEmpty {
                    self.addLog("🚀 隔离实例已启动 (PID: \(pid))", type: .success)
                } else {
                    self.addLog("⏳ 实例启动中，请稍候...", type: .info)
                }
            }
        }
    }

    private func startCodexInstance() {
        guard let _ = codexAppPath() else {
            isCodexInstalled = false
            addLog("❌ Codex Desktop 未安装或应用已损坏（缺少可执行文件）", type: .error, client: .codex)
            return
        }
        guard !isCodexInstanceStarting && !isCodexInstanceStopping else {
            addLog("⚠️ Codex 操作进行中，请稍候", type: .warning, client: .codex)
            return
        }
        guard !isCodexInstanceRunning else {
            addLog("⚠️ Codex 隔离实例已在运行 (PID: \(codexInstancePID))", type: .warning, client: .codex)
            return
        }
        guard isCodexConfigured else {
            addLog("⚠️ 请先初始化 Codex 隔离环境", type: .warning, client: .codex)
            return
        }
        guard let profile = activeProfile else {
            addLog("⚠️ 没有激活的 Codex 配置", type: .warning, client: .codex)
            return
        }

        isCodexInstanceStarting = true
        if profile.isDirectMode || profile.isCcSwitchMode {
            isCodexProxyRunning = false
            guard saveCodexConfigToDisk() else {
                isCodexInstanceStarting = false
                return
            }
            launchCodexInstance()
            return
        }

        addLog("⏳ 正在准备 Codex 隔离实例...", type: .info, client: .codex)
        let proxyStarted = startCodexProxy()
        DispatchQueue.main.asyncAfter(deadline: .now() + (proxyStarted ? 1.2 : 0)) {
            guard proxyStarted && self.isProxyPortReachable(self.codexProxyPort) else {
                self.isCodexProxyRunning = false
                self.isCodexInstanceStarting = false
                self.addLog("❌ Codex 代理端口未监听，已取消启动", type: .error, client: .codex)
                return
            }
            guard self.activeProfile == profile, self.saveCodexConfigToDisk() else {
                self.stopCodexProxy()
                self.addLog("配置已变更或写入失败，请重新启动 Codex。", type: .warning, client: .codex)
                self.isCodexInstanceStarting = false
                return
            }
            self.launchCodexInstance()
        }
    }

    private func launchCodexInstance() {
        guard let appPath = codexAppPath() else {
            isCodexInstalled = false
            isCodexInstanceStarting = false
            addLog("❌ Codex Desktop 未安装或应用已损坏（缺少可执行文件）", type: .error, client: .codex)
            return
        }
        guard let profile = activeProfile else {
            isCodexInstanceStarting = false
            addLog("⚠️ 没有激活的 Codex 配置", type: .warning, client: .codex)
            return
        }
        let directApiKey = profile.isDirectMode ? apiKey(for: profile) : ""
        if profile.isDirectMode && directApiKey.isEmpty {
            isCodexInstanceStarting = false
            addLog("❌ 直连模式缺少 API Key，无法启动 Codex", type: .error, client: .codex)
            return
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var arguments = [
            "-n",
            "--env", "CODEX_HOME=\(codexHomeDir)",
        ]
        if profile.isDirectMode {
            arguments += ["--env", "\(codexAPIKeyEnvironment)=\(directApiKey)"]
        }
        arguments += ["-a", appPath, "--args", "--user-data-dir=\(codexUserDataDir)"]
        task.arguments = arguments
        let errorPipe = Pipe()
        task.standardOutput = Pipe()
        task.standardError = errorPipe
        task.terminationHandler = { [weak self] process in
            let detail = String(
                data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard process.terminationStatus != 0 else { return }
            DispatchQueue.main.async {
                self?.isCodexInstanceStarting = false
                self?.addLog("❌ Codex 启动失败\(detail.isEmpty ? "" : ": \(detail)")", type: .error, client: .codex)
            }
        }
        do {
            try task.run()
            defaults.removeObject(forKey: "ck.pendingProfile.codex")
            addLog("🚀 正在启动 Codex 隔离实例...", type: .info, client: .codex)
        } catch {
            isCodexInstanceStarting = false
            addLog("❌ Codex 启动失败: \(error.localizedDescription)", type: .error, client: .codex)
            return
        }

        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 3) {
            let pid = self.runningCodexInstancePID()
            DispatchQueue.main.async {
                self.codexInstancePID = pid
                self.isCodexInstanceRunning = !pid.isEmpty
                self.isCodexInstanceStarting = false
                if pid.isEmpty {
                    self.addLog("⏳ Codex 实例仍在启动，请稍候...", type: .info, client: .codex)
                } else {
                    self.addLog("🚀 Codex 隔离实例已启动 (PID: \(pid))", type: .success, client: .codex)
                }
            }
        }
    }

    private func stopCodexInstance() async {
        guard !isCodexInstanceStarting && !isCodexInstanceStopping else {
            addLog("⚠️ Codex 操作进行中，请稍候", type: .warning, client: .codex)
            return
        }
        guard isCodexInstanceRunning, !codexInstancePID.isEmpty else {
            addLog("⚠️ 没有运行中的 Codex 隔离实例", type: .warning, client: .codex)
            return
        }

        let savedPID = codexInstancePID
        await MainActor.run {
            isCodexInstanceStopping = true
            addLog("⏹ 正在停止 Codex 隔离实例 (PID: \(savedPID))...", type: .info, client: .codex)
        }
        await runCommand("/bin/kill", arguments: [savedPID])
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await runCommand("/usr/bin/pkill", arguments: ["-f", "user-data-dir=\(codexUserDataDir)"])
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        var finalPID = runningCodexInstancePID()
        if !finalPID.isEmpty {
            await runCommand("/usr/bin/pkill", arguments: ["-9", "-f", "user-data-dir=\(codexUserDataDir)"])
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            finalPID = runningCodexInstancePID()
        }

        let resultPID = finalPID
        await MainActor.run {
            codexInstancePID = resultPID
            isCodexInstanceRunning = !resultPID.isEmpty
            isCodexInstanceStopping = false
            stopCodexProxy()
            addLog(
                resultPID.isEmpty ? "✅ Codex 隔离实例已完全停止" : "❌ Codex 仍有进程未能终止 (PID: \(resultPID))",
                type: resultPID.isEmpty ? .success : .error,
                client: .codex
            )
        }
    }

    func stopInstance() async {
        if selectedClient == .codex {
            await stopCodexInstance()
            return
        }
        guard !isInstanceStarting && !isInstanceStopping else {
            addLog("⚠️ 操作进行中，请稍候", type: .warning)
            return
        }

        guard isInstanceRunning, !instancePID.isEmpty else {
            addLog("⚠️ 没有运行中的实例", type: .warning)
            return
        }

        let savedPID = instancePID
        await MainActor.run {
            isInstanceStopping = true
            addLog("⏹ 正在停止实例 (PID: \(savedPID))...", type: .info)
        }

        // Step 1: Send SIGTERM to main process
        await runCommand("/bin/kill", arguments: [savedPID])

        // Step 2: Wait and cleanup process tree
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await runCommand("/usr/bin/pkill", arguments: ["-f", "user-data-dir=\(dataDir)"])

        // Step 3: Check for remaining processes
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let firstCheckPid = await runningInstancePIDAsync()

        // Step 4: Force kill if needed
        var finalPid = firstCheckPid
        if !firstCheckPid.isEmpty {
            let warningPid = firstCheckPid
            await MainActor.run {
                addLog("⚠️ 仍有残留进程 (PID: \(warningPid))，尝试强制终止...", type: .warning)
            }
            await runCommand("/usr/bin/pkill", arguments: ["-9", "-f", "user-data-dir=\(dataDir)"])
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            finalPid = await runningInstancePIDAsync()
        }

        // Step 5: Final state update
        let resultPid = finalPid
        await MainActor.run {
            instancePID = resultPid
            isInstanceRunning = !resultPid.isEmpty
            isInstanceStopping = false
            stopClaudeProxy()
            if resultPid.isEmpty {
                addLog("✅ 实例已完全停止", type: .success)
            } else {
                addLog("❌ 仍有进程未能终止 (PID: \(resultPid))", type: .error)
            }
        }
    }

    private func runCommand(_ path: String, arguments: [String]) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.standardOutput = Pipe()
                process.standardError = Pipe()
                try? process.run()
                process.waitUntilExit()
                continuation.resume()
            }
        }
    }

    private func runningInstancePIDAsync() async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let pid = self.runningInstancePID()
                continuation.resume(returning: pid)
            }
        }
    }

    func openDataDir() {
        let path = selectedClient == .claude ? dataDir : codexDataDir
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
        addLog("📁 已打开数据目录", type: .info)
    }

    func addLog(_ message: String, type: LogType? = nil, client: ManagedClient? = nil) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let time = formatter.string(from: Date())

        let logType: LogType
        if let t = type {
            logType = t
        } else {
            if message.hasPrefix("✅") { logType = .success }
            else if message.hasPrefix("❌") { logType = .error }
            else if message.hasPrefix("⚠️") { logType = .warning }
            else { logType = .info }
        }

        let logClient = client ?? selectedClient
        DispatchQueue.main.async {
            self.logs.insert(LogEntry(time: time, message: message, type: logType, client: logClient), at: 0)
            if self.logs.count > 100 { self.logs.removeLast() }
        }
    }

    func clearLogs() {
        logs.removeAll { $0.client == selectedClient }
    }

    func setProxyPort(_ port: Int, for client: ManagedClient) {
        if client == .claude {
            proxyPort = port
            defaults.set(port, forKey: proxyPortKey)
        } else {
            codexProxyPort = port
            defaults.set(port, forKey: codexProxyPortKey)
        }
    }
}

// MARK: - Content View

struct ContentView: View {
    @StateObject private var manager = ClaudexDualManager()
    @StateObject private var updateManager = AppUpdateManager()
    @State private var selectedTab: AppTab = .status
    @State private var timer: Timer?
    @State private var showClientInstallPrompt = false
    @State private var showUpdatePrompt = false
    @AppStorage("appearancePreference") private var appearancePreference = AppAppearance.system.rawValue

    var body: some View {
        HStack(spacing: 0) {
            AppSidebar(selectedTab: $selectedTab, appearancePreference: $appearancePreference, manager: manager)

            Divider()

            Group {
                switch selectedTab {
                case .status:
                    StatusTab(manager: manager)
                case .configuration:
                    ConfigurationTab(manager: manager)
                case .logs:
                    LogsTab(manager: manager)
                case .about:
                    AboutTab(updateManager: updateManager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(AppTheme.canvas)
        }
        .tint(manager.selectedClient.tint)
        // SwiftUI hands launch focus to the first focusable control, which
        // painted a blue ring over whatever happened to come first (a sidebar
        // tab, then the appearance menu). Buttons and menus here show their
        // own selected state, so suppress the ring app-wide.
        .withoutFocusRing()
        .preferredColorScheme(AppAppearance(rawValue: appearancePreference)?.colorScheme)
        // The configuration tab is the widest page; below this the root
        // HStack overflows and the whole window content drifts left.
        .frame(minWidth: 1120, minHeight: 680)
        .alert("未检测到 \(manager.selectedClient.desktopTitle)", isPresented: $showClientInstallPrompt) {
            Button("前往下载") {
                manager.openSelectedDownloadPage()
            }
            Button("重新检测") {
                manager.refreshStatus()
                if !manager.selectedIsInstalled {
                    DispatchQueue.main.async {
                        showClientInstallPrompt = true
                    }
                }
            }
            Button("稍后", role: .cancel) {}
        } message: {
            Text("ClaudexDual 需要 \(manager.selectedClient.desktopTitle) 才能启动隔离实例。请先安装客户端，然后返回并重新检测。")
        }
        .sheet(isPresented: $showUpdatePrompt) {
            UpdateAvailableSheet(updateManager: updateManager, isPresented: $showUpdatePrompt)
        }
        .onAppear {
            NSLog("[CD] ContentView.onAppear")
            manager.refreshStatus()
            showClientInstallPrompt = !manager.selectedIsInstalled
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let hasUpdate = await updateManager.checkForUpdates()
                if hasUpdate && !showClientInstallPrompt {
                    showUpdatePrompt = true
                }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
                DispatchQueue.global(qos: .background).async {
                    self.manager.checkRunningInstance()
                    self.manager.checkProxyRunning()
                    self.manager.checkCodexRunningInstance()
                    self.manager.checkCodexProxyRunning()
                }
            }
        }
        .onChange(of: manager.selectedClient) { _ in
            manager.refreshStatus()
            showClientInstallPrompt = !manager.selectedIsInstalled
        }
        .onDisappear {
            timer?.invalidate()
        }
    }
}

private struct ClientLogo: View {
    let client: ManagedClient
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: client.icon)
                    .font(.system(size: size * 0.43, weight: .semibold))
                    .foregroundColor(client.tint)
                    .frame(width: size * 0.8, height: size * 0.8)
                    .background(client.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.2))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: scheme) { image = installedIcon() }
    }

    private func installedIcon() -> NSImage? {
        // The combined ChatGPT app ships a separate Codex icon for each appearance.
        if client == .codex {
            let variant = scheme == .dark ? "dark-color" : "light"
            if let logo = NSImage(contentsOfFile: "/Applications/ChatGPT.app/Contents/Resources/icon-codex-\(variant).png") {
                return logo
            }
        }
        let path = "/Applications/\(client.title).app"
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return NSWorkspace.shared.icon(forFile: path)
    }
}

struct AppSidebar: View {
    @Binding var selectedTab: AppTab
    @Binding var appearancePreference: String
    @ObservedObject var manager: ClaudexDualManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("ClaudexDual")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                    Text("Desktop Console")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 12)

            VStack(spacing: 7) {
                ForEach(ManagedClient.allCases) { client in
                    clientButton(client)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            Divider().padding(.horizontal, 16).padding(.vertical, 18)

            VStack(spacing: 5) {
                ForEach([AppTab.status, .configuration, .logs], id: \.rawValue) { tab in
                    SidebarItem(tab: tab, isSelected: selectedTab == tab, tint: manager.selectedClient.tint) {
                        selectedTab = tab
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 12)

            SidebarItem(tab: .about, isSelected: selectedTab == .about, tint: manager.selectedClient.tint) {
                selectedTab = .about
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)

            Menu {
                ForEach(AppAppearance.allCases) { appearance in
                    Button(action: { appearancePreference = appearance.rawValue }) {
                        Label(appearance.title, systemImage: appearancePreference == appearance.rawValue ? "checkmark" : appearance.icon)
                    }
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: currentAppearance.icon)
                        .frame(width: 18)
                    Text("外观")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text(currentAppearance.title)
                        .font(.system(size: 10))
                        .foregroundColor(AppTheme.muted)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(AppTheme.muted)
                }
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background(AppTheme.surface.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppTheme.border, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .padding(.horizontal, 12)
            .padding(.bottom, 16)
        }
        .frame(width: 216)
        .background(AppTheme.sidebar.opacity(0.88))
    }

    private func clientButton(_ client: ManagedClient) -> some View {
        let selected = manager.selectedClient == client
        let claude = client == .claude
        let running = claude ? manager.isInstanceRunning : manager.isCodexInstanceRunning
        let starting = claude ? manager.isInstanceStarting : manager.isCodexInstanceStarting
        let stopping = claude ? manager.isInstanceStopping : manager.isCodexInstanceStopping
        let installed = claude ? manager.isClaudeInstalled : manager.isCodexInstalled
        let status = starting ? "启动中" : stopping ? "停止中" : running ? "运行中" : installed ? "未运行" : "未安装"
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            manager.selectedClient = client
            selectedTab = .status
        } label: {
            HStack(spacing: 10) {
                ClientLogo(client: client, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(client.title)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundColor(selected ? client.tint : AppTheme.ink)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(starting || stopping ? AppTheme.warning : running ? AppTheme.success : AppTheme.muted)
                            .frame(width: 6, height: 6)
                        Text(status).font(.system(size: 11)).foregroundColor(AppTheme.inkSecondary)
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16)).foregroundColor(client.tint)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 62)
            .background(selected ? client.tint.opacity(0.13) : AppTheme.surface.opacity(0.65), in: shape)
            .overlay(shape.stroke(selected ? client.tint.opacity(0.8) : AppTheme.border, lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(client.desktopTitle)，\(status)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint("打开\(client.title)启动页")
        .help("打开 \(client.desktopTitle) 启动页")
    }

    private var currentAppearance: AppAppearance {
        AppAppearance(rawValue: appearancePreference) ?? .system
    }
}

struct SidebarItem: View {
    let tab: AppTab
    let isSelected: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 22)
                Text(tab.rawValue)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            .foregroundColor(isSelected ? tint : AppTheme.ink)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? tint.opacity(0.11) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PageHeader<Trailing: View>: View {
    var client: ManagedClient? = nil
    let eyebrow: String
    let title: String
    let subtitle: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let client {
                ClientLogo(client: client, size: 64).id(client)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(eyebrow)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(client?.tint ?? AppTheme.accent)
                Text(title)
                    .font(.system(size: 22, weight: .bold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            Spacer()
            trailing
        }
    }
}

// MARK: - Status Tab

struct StatusTab: View {
    @ObservedObject var manager: ClaudexDualManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(
                    client: manager.selectedClient,
                    eyebrow: "启动页",
                    title: manager.selectedClient.desktopTitle,
                    subtitle: "管理隔离实例、运行环境与代理服务"
                ) {
                    HStack(spacing: 8) {
                        Button(action: manager.openDataDir) {
                            Label("数据目录", systemImage: "folder")
                        }
                        .buttonStyle(.bordered)

                        Button(action: manager.refreshStatus) {
                            Image(systemName: "arrow.clockwise")
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(.bordered)
                        .disabled(manager.selectedIsInstanceStarting || manager.selectedIsInstanceStopping)
                        .help("刷新状态")
                    }
                }

                if !manager.selectedIsInstalled {
                    ClientInstallationNotice(manager: manager)
                }

                DeveloperModeStatusCard(manager: manager)

                HStack(spacing: 12) {
                    StatusCard(
                        title: manager.selectedClient.desktopTitle,
                        subtitle: manager.selectedIsInstalled ? "已安装" : "未安装",
                        icon: "macwindow",
                        color: manager.selectedIsInstalled ? AppTheme.success : AppTheme.danger,
                        detail: manager.selectedIsInstalled ? "应用已就绪" : "请先安装应用"
                    )

                    StatusCard(
                        title: "隔离实例",
                        subtitle: instanceStatusText,
                        icon: manager.selectedIsInstanceStarting || manager.selectedIsInstanceStopping ? "hourglass" : "cpu",
                        color: instanceStatusColor,
                        detail: manager.selectedIsInstanceRunning ? "PID \(manager.selectedInstancePID)" : "等待启动"
                    )

                    StatusCard(
                        title: "代理服务",
                        subtitle: proxyStatusText,
                        icon: "arrow.triangle.2.circlepath",
                        color: proxyStatusColor,
                        detail: proxyDetail
                    )
                }

                if let profile = manager.activeProfile {
                    ActiveProfileCard(
                        profile: profile,
                        manager: manager,
                        instanceStatusText: instanceStatusText,
                        instanceStatusColor: instanceStatusColor
                    )
                }
            }
            .padding(28)
        }
        .pageContent()
    }

    private var instanceStatusText: String {
        if manager.selectedIsInstanceStarting { return "启动中" }
        if manager.selectedIsInstanceStopping { return "停止中" }
        return manager.selectedIsInstanceRunning ? "运行中" : "未运行"
    }

    private var instanceStatusColor: Color {
        if manager.selectedIsInstanceStarting || manager.selectedIsInstanceStopping { return AppTheme.warning }
        return manager.selectedIsInstanceRunning ? AppTheme.success : Color.secondary
    }

    private var proxyStatusText: String {
        if manager.selectedNeedsProfileRestart { return "待切换" }
        if manager.activeProfile?.isCcSwitchMode == true { return "CC-Switch" }
        if manager.activeProfile?.isDirectMode == true { return "直连" }
        return manager.selectedIsProxyRunning ? "运行中" : "未运行"
    }

    private var proxyStatusColor: Color {
        if manager.selectedNeedsProfileRestart { return AppTheme.warning }
        if manager.activeProfile?.isCcSwitchMode == true || manager.activeProfile?.isDirectMode == true { return AppTheme.info }
        return manager.selectedIsProxyRunning ? AppTheme.success : Color.secondary
    }

    private var proxyDetail: String {
        if manager.selectedNeedsProfileRestart { return "重启后使用所选配置" }
        if let profile = manager.activeProfile, profile.isCcSwitchMode {
            return profile.effectiveCcSwitchUrl
        }
        if let profile = manager.activeProfile, profile.isDirectMode {
            return profile.effectiveApiBaseUrl
        }
        return "本地端口 \(manager.selectedProxyPort)"
    }
}

struct ClientInstallationNotice: View {
    @ObservedObject var manager: ClaudexDualManager

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(AppTheme.danger)

            VStack(alignment: .leading, spacing: 4) {
                Text("需要先安装 \(manager.selectedClient.desktopTitle)")
                    .font(.system(size: 14, weight: .bold))
                Text("未在“应用程序”文件夹中检测到客户端，安装完成后请重新检测。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button("重新检测", action: manager.refreshStatus)
                .buttonStyle(.bordered)

            Button("前往下载", action: manager.openSelectedDownloadPage)
                .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .appCard(borderColor: AppTheme.danger.opacity(0.35))
    }
}

// MARK: - Active Profile Card

struct ActiveProfileCard: View {
    let profile: ConfigProfile
    @ObservedObject var manager: ClaudexDualManager
    let instanceStatusText: String
    let instanceStatusColor: Color

    var body: some View {
        HStack(alignment: .center, spacing: 22) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(manager.selectedClient.tint)
                    Text(manager.selectedNeedsProfileRestart ? "待应用配置 · 停止并重新启动后生效" : "当前配置")
                        .font(.system(size: 15, weight: .bold))
                    Text(instanceStatusText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(instanceStatusColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(instanceStatusColor.opacity(0.14), in: Capsule())
                }

                HStack(alignment: .top, spacing: 24) {
                    ProfileInfoBlock(label: "配置名称", value: profile.name)
                    ProfileInfoBlock(
                        label: "代理模式",
                        value: profile.isCcSwitchMode ? "CC Switch" : (profile.isDirectMode ? "直连" : "本地代理")
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .frame(height: 72)

            primaryAction
        }
        .padding(20)
        .appCard(borderColor: manager.selectedClient.tint.opacity(0.18))
    }

    @ViewBuilder
    private var primaryAction: some View {
        if manager.selectedIsInstanceRunning || manager.selectedIsInstanceStopping {
            CompactActionButton(
                title: manager.selectedIsInstanceStopping ? "停止中" : "停止 \(manager.selectedClient.title)",
                icon: manager.selectedIsInstanceStopping ? "hourglass" : "stop.fill",
                color: AppTheme.danger,
                isDestructive: true,
                isLoading: manager.selectedIsInstanceStopping,
                disabled: !manager.selectedIsInstanceRunning || manager.selectedIsInstanceStarting || manager.selectedIsInstanceStopping
            ) {
                Task { await manager.stopInstance() }
            }
        } else {
            CompactActionButton(
                title: manager.selectedIsInstanceStarting ? "启动中" : "启动 \(manager.selectedClient.title)",
                icon: manager.selectedIsInstanceStarting ? "hourglass" : "play.fill",
                color: manager.selectedClient.tint,
                isLoading: manager.selectedIsInstanceStarting,
                disabled: manager.selectedIsInstanceStarting || manager.selectedIsInstanceStopping || !manager.selectedIsInstalled || !manager.selectedIsEnvironmentReady
            ) {
                manager.startInstance()
            }
        }
    }
}

struct ProfileInfoBlock: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CompactActionButton: View {
    let title: String
    let icon: String
    let color: Color
    var isDestructive: Bool = false
    var isLoading: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 20, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 14, weight: .bold))
            }
            .foregroundColor(isDestructive ? color : AppTheme.surface)
            .frame(width: 150, height: 46)
            .background(
                isDestructive ? color.opacity(disabled ? 0.04 : 0.08) : color.opacity(disabled ? 0.38 : 1),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isDestructive ? color.opacity(disabled ? 0.12 : 0.34) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

// MARK: - Status Card

struct StatusCard: View {
    let title: String
    let subtitle: String
    let icon: String
    let color: Color
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(color.opacity(0.12))
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(color)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Text(subtitle)
                    .font(.system(size: 14, weight: .bold))
                if let detail = detail {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
        }
        .padding(15)
        .frame(maxWidth: .infinity, minHeight: 78)
        .appCard(cornerRadius: 10, borderColor: AppTheme.border)
    }
}

struct DeveloperModeStatusCard: View {
    @ObservedObject var manager: ClaudexDualManager

    private var statusColor: Color {
        manager.selectedIsEnvironmentReady ? AppTheme.success : AppTheme.warning
    }

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(statusColor.opacity(0.12))
                Image(systemName: manager.selectedIsEnvironmentReady ? "checkmark.shield.fill" : "hammer.fill")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundColor(statusColor)
            }
            .frame(width: 54, height: 54)

            VStack(alignment: .leading, spacing: 5) {
                Text(manager.selectedClient == .claude ? "开发者模式" : "隔离环境")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Text(manager.selectedIsEnvironmentReady ? "环境已就绪" : "需要初始化")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                Text(manager.selectedIsConfigured ? "第三方模型配置已就绪，可直接启动隔离实例" : "创建隔离数据目录并初始化网关配置")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button(action: manager.enableDeveloperMode) {
                Label(manager.selectedIsEnvironmentReady ? "已就绪" : "一键初始化", systemImage: manager.selectedIsEnvironmentReady ? "checkmark" : "power")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(manager.selectedIsEnvironmentReady ? .white : AppTheme.surface)
                    .frame(width: 120, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(manager.selectedIsEnvironmentReady ? statusColor.opacity(0.68) : AppTheme.ink)
                    )
            }
            .buttonStyle(.plain)
            .disabled(manager.selectedIsEnvironmentReady || manager.selectedIsInstanceStarting || manager.selectedIsInstanceStopping)
        }
        .padding(18)
        .appCard(borderColor: AppTheme.border)
    }
}

// MARK: - Action Button

struct ActionButton: View {
    let title: String
    let icon: String
    let color: Color
    var isSecondary: Bool = false
    var isLoading: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if !isSecondary {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(disabled ? color.opacity(0.4) : color)
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(disabled ? color.opacity(0.2) : color.opacity(0.5), lineWidth: 1)
                        .background(Color.clear)
                }
                HStack(spacing: 8) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: icon)
                    }
                    Text(title)
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(isSecondary ? (disabled ? color.opacity(0.4) : color) : .white)
            }
            .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

// MARK: - Configuration Tab

struct ConfigurationTab: View {
    @ObservedObject var manager: ClaudexDualManager
    @State private var isNewProfile = false
    @State private var editingProfileID: UUID?

    private var editingProfile: ConfigProfile? {
        manager.sharedProfiles.first { $0.id == editingProfileID } ?? manager.activeProfile
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PageHeader(
                client: manager.selectedClient,
                eyebrow: "共享配置",
                title: "\(manager.selectedClient.title) 推理配置",
                subtitle: "点选配置可查看或编辑。点击「设为当前」后，两个客户端下次启动时使用该配置。"
            ) {
                Button(action: {
                    isNewProfile = true
                }) {
                    Label("新建配置", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(AppTheme.surface)
                        .padding(.horizontal, 13)
                        .frame(height: 32)
                        .background(AppTheme.ink, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }

            if let warning = manager.profileWarning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundColor(.orange)
            }
            HStack(spacing: 0) {
            // Left: Profile List
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("配置列表")
                            .font(.system(size: 13, weight: .bold))
                        Text("\(manager.sharedProfiles.count) 个配置")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(14)

                Divider()

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(manager.sharedProfiles) { profile in
                            ProfileRow(
                                client: manager.selectedClient,
                                profile: profile,
                                isActive: manager.sharedActiveProfileId == profile.id,
                                isSelected: !isNewProfile && editingProfile?.id == profile.id
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                isNewProfile = false
                                editingProfileID = profile.id
                            }
                            .contextMenu {
                                Button("复制配置") {
                                    manager.duplicateProfile(id: profile.id)
                                }
                                Divider()
                                Button("删除") {
                                    manager.deleteProfile(id: profile.id)
                                }
                                .disabled(manager.sharedProfiles.count <= 1)
                            }
                        }
                    }
                    .padding(9)
                }
            }
            .frame(width: 210)
            .background(AppTheme.surface.opacity(0.48))

            Divider()

            // Right: Profile Editor
            if isNewProfile {
                ProfileEditor(
                    manager: manager,
                    profile: nil,
                    onSave: { newProfile in
                        guard let profile = manager.addProfile(
                            name: newProfile.name,
                            apiBaseUrl: newProfile.apiBaseUrl,
                            apiKey: newProfile.apiKey,
                            authScheme: newProfile.effectiveAuthScheme,
                            modelName: newProfile.modelName,
                            allowedHosts: newProfile.allowedHosts,
                            proxyMode: newProfile.proxyMode,
                            ccSwitchUrl: newProfile.ccSwitchUrl,
                            claudeApiBaseUrl: newProfile.claudeApiBaseUrl,
                            codexApiBaseUrl: newProfile.codexApiBaseUrl,
                            modelMappingNames: newProfile.modelMappingNames,
                            modelMappings: newProfile.modelMappings,
                            codexDisplayName: newProfile.codexDisplayName,
                            codexRequestModel: newProfile.codexRequestModel,
                            codexExtraMappings: newProfile.codexExtraMappings,
                            codexModelCatalog: newProfile.codexModelCatalog
                        ) else { return }
                        editingProfileID = profile.id
                        isNewProfile = false
                    },
                    onCancel: {
                        isNewProfile = false
                    }
                )
                .id("new-profile")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let profile = editingProfile {
                ProfileEditor(
                    manager: manager,
                    profile: profile,
                    onSave: { updated in
                        manager.updateProfile(
                            id: profile.id,
                            name: updated.name,
                            apiBaseUrl: updated.apiBaseUrl,
                            apiKey: updated.apiKey,
                            authScheme: updated.effectiveAuthScheme,
                            modelName: updated.modelName,
                            allowedHosts: updated.allowedHosts,
                            proxyMode: updated.proxyMode,
                            ccSwitchUrl: updated.ccSwitchUrl,
                            claudeApiBaseUrl: updated.claudeApiBaseUrl,
                            codexApiBaseUrl: updated.codexApiBaseUrl,
                            modelMappingNames: updated.modelMappingNames,
                            modelMappings: updated.modelMappings,
                            codexDisplayName: updated.codexDisplayName,
                            codexRequestModel: updated.codexRequestModel,
                            codexExtraMappings: updated.codexExtraMappings,
                            codexModelCatalog: updated.codexModelCatalog
                        )
                    },
                    onCancel: nil
                )
                .id(profile.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack {
                    Spacer()
                    Text("选择或创建一个配置")
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            }
            .appCard(cornerRadius: 10)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .disabled(manager.profilesReadOnly)
        .padding(28)
        .pageContent()
    }
}

// MARK: - Profile Row

struct ProfileRow: View {
    let client: ManagedClient
    let profile: ConfigProfile
    let isActive: Bool
    let isSelected: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? client.tint.opacity(0.11) : Color.clear)
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isSelected ? client.tint.opacity(0.28) : Color.clear, lineWidth: 1)

            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(isActive ? AppTheme.success.opacity(0.14) : Color.secondary.opacity(0.09))
                    Image(systemName: isActive ? "checkmark" : "network")
                        .foregroundColor(isActive ? AppTheme.success : .secondary)
                        .font(.system(size: 10, weight: .bold))
                }
                .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.name)
                        .font(.system(size: 12, weight: .semibold))
                    Text(profile.isCcSwitchMode ? "CC Switch" : (profile.isDirectMode ? "直连" : (client == .claude ? profile.effectiveUpstreamModel : profile.effectiveCodexClientModel)))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if isSelected {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(client.tint)
                }
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 10)
        }
    }
}

// MARK: - Profile Editor

struct ProfileEditor: View {

    @ObservedObject var manager: ClaudexDualManager
    let profile: ConfigProfile?
    let onSave: (ConfigProfile) -> Void
    let onCancel: (() -> Void)?

    @State private var name: String = ""
    @State private var claudeApiBaseUrl: String = ""
    @State private var codexApiBaseUrl: String = ""
    @State private var apiKey: String = ""
    @State private var authScheme: String = "bearer"
    @State private var modelName: String = ""
    @State private var modelMappings: [ModelMapping] = []
    @State private var codexExtraMappings: [CodexModelMapping] = []
    @State private var codexCatalogModels: [CodexCatalogModel] = []
    @State private var codexDisplayName: String = ""
    @State private var codexRequestModel: String = ""
    private var selectedMappingClient: ManagedClient { manager.selectedClient }
    @State private var fetchedModelNames: [String] = []
    @State private var modelFetchMessage: String = ""
    @State private var isFetchingModels = false
    @State private var allowedHosts: String = ""
    @State private var claudeProxyPort: String = ""
    @State private var codexProxyPort: String = ""
    @State private var showApiKey = false
    @State private var proxyMode: String = "localProxy"
    @State private var ccSwitchUrl: String = ConfigProfile.defaultCcSwitchUrl
    // Everything most users never touch lives behind one collapsed group.
    // It opens by itself for a profile that already deviates from defaults.
    @State private var showAdvanced = false
    // Snapshot of the normalized draft at load/save time, used to detect
    // unsaved edits so the save button can gray out when nothing changed.
    @State private var savedDraft: ConfigProfile?
    @State private var showSavedFeedback = false

    var isNew: Bool { profile == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(isNew ? "新建配置" : "编辑配置")
                                .font(.system(size: 18, weight: .bold, design: .rounded))
                            Text(isNew ? "填写连接信息并创建新的推理环境" : "修改当前配置的网关与认证参数")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if let cancel = onCancel {
                            Button("取消", action: cancel)
                                .buttonStyle(.plain)
                                .foregroundColor(.secondary)
                        }
                    }

                    connectionSettings
                }
                .padding(20)
            }

            Divider()

            actionBar
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(AppTheme.surfaceSoft)
        }
        .onAppear {
            NSLog("[CD] ProfileEditor.onAppear, isNew=\(isNew)")
            loadProfile()
        }
        .onChange(of: profile?.id) { _ in
            loadProfile()
        }
        .onChange(of: proxyMode) { newMode in
            if newMode == "direct" {
                authScheme = "bearer"
            }
        }
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("连接设置", systemImage: "network")
                .font(.system(size: 13, weight: .semibold))

            Divider()

            ConfigField(title: "配置名称", prompt: "如：Coding Plan", text: $name)

            modeFields
            advancedSettings
        }
        .padding(15)
        .background(AppTheme.surfaceSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppTheme.border, lineWidth: 1))
    }

    @ViewBuilder
    private var modeFields: some View {
        if proxyMode == "ccSwitch" {
            ConfigField(title: "CC Switch 地址", prompt: "http://127.0.0.1:15721", text: $ccSwitchUrl)
            modelMappingEditor
            Text("CC Switch 模式下，实际请求模型还需要在 CC Switch 中配置为可用模型。")
                .font(.system(size: 11))
                .foregroundColor(AppTheme.muted)
        } else {
            ConfigField(
                title: "API Base URL（Claude / Anthropic）",
                prompt: "https://api.example.com/apps/anthropic",
                text: $claudeApiBaseUrl
            )
            Text("Claude 使用 /v1/messages；Codex 端点、代理模式、端口等在下方「高级设置」里调整。")
                .font(.system(size: 11))
                .foregroundColor(AppTheme.muted)
            apiKeyField
            if proxyMode == "direct" {
                ConfigField(
                    title: "Claude 实际请求模型",
                    prompt: ConfigProfile.defaultUpstreamModel,
                    text: $modelName
                )
                codexModelCatalogEditor
            } else {
                modelMappingEditor
            }
        }
    }

    private var advancedSettings: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 15) {
                VStack(alignment: .leading, spacing: 6) {
                    fieldLabel("代理模式")
                    Picker("", selection: $proxyMode) {
                        Text("本地代理").tag("localProxy")
                        Text("CC Switch").tag("ccSwitch")
                        Text("直连").tag("direct")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                if proxyMode != "ccSwitch" {
                    ConfigField(
                        title: "Codex API Base URL（OpenAI）",
                        prompt: "https://api.example.com/v1",
                        text: $codexApiBaseUrl
                    )
                    Text("只用 Claude Desktop 可以留空；Codex 使用 /v1/responses，上游需兼容 OpenAI Responses API。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.muted)
                    authSchemeField
                }

                if proxyMode == "localProxy" {
                    proxyPortField
                }

                ConfigField(title: "出站主机白名单", prompt: "* 表示允许所有，多个用逗号分隔", text: $allowedHosts)
            }
            .padding(.top, 12)
        } label: {
            Label("高级设置", systemImage: "slider.horizontal.3")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(AppTheme.inkSecondary)
        }
    }

    // A profile that already differs from the defaults would otherwise hide
    // its own settings behind a collapsed group the user never opens.
    private var advancedDiffersFromDefaults: Bool {
        if proxyMode != "localProxy" { return true }
        if authScheme != "bearer" { return true }
        if !codexApiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let hosts = allowedHosts.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hosts.isEmpty && hosts != "*" { return true }
        if manager.proxyPort != 3456 || manager.codexProxyPort != 3460 { return true }
        return false
    }

    private var modelMappingEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Image(systemName: selectedMappingClient == .claude ? "sparkle" : "terminal")
                            .foregroundColor(mappingClientColor)
                        Text(selectedMappingClient == .claude ? "Claude 模型映射" : "Codex 模型目录")
                            .font(.system(size: 13, weight: .semibold))
                        Text(selectedMappingClient == .claude ? "ANTHROPIC" : "OPENAI")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .tracking(0.5)
                            .foregroundColor(mappingClientColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(mappingClientColor.opacity(0.11), in: Capsule())
                    }
                    Text(selectedMappingClient == .claude
                         ? "Claude 按角色映射模型，也可新增自定义别名；1M 只是上下文能力声明。"
                         : "Codex 菜单由模型目录生成；获取列表只提供上游模型候选，添加模型才会加入 Codex 菜单。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.muted)
                }
            }

            HStack(spacing: 8) {
                if selectedMappingClient == .claude {
                    Button(action: applyOneClickModelMapping) {
                        Label("全部设为首个", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.bordered)
                    .disabled(fetchedModelNames.isEmpty)
                    .help(fetchedModelNames.isEmpty
                          ? "先获取模型列表，再把当前平台所有映射的实际请求模型设为列表第一个模型"
                          : "把当前平台所有映射的实际请求模型覆盖为 \(fetchedModelNames[0])，左侧模型标识不变")
                }
                Button(action: fetchModelList) {
                    Label(isFetchingModels ? "读取中…" : "获取模型列表", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.bordered)
                .disabled(isFetchingModels)
                .help("读取当前配置上游可用的模型 ID，供实际请求模型下拉选择；不会新增行或改写模型字段")
                Button {
                    if selectedMappingClient == .claude {
                        addCustomMapping()
                    } else {
                        addCodexCatalogModel()
                    }
                } label: {
                    Label("添加模型", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .help(selectedMappingClient == .claude
                      ? "新增一条 Claude 模型别名与上游模型的映射"
                      : "新增一条 Codex 模型目录项")
                Spacer(minLength: 0)
            }

            if selectedMappingClient == .claude {
                HStack {
                    let updated = ConfigProfile.updatingAliases(modelMappings, fillEmpty: true)
                    Button("更新为官方最新别名") { modelMappings = updated }
                        .disabled(updated == modelMappings)
                        .help("使用当前应用内置的别名，保存配置后生效")
                    Text("仅更新旧版或空白名称，保留自定义名称、上游模型和 1M 设置")
                        .font(.caption)
                        .foregroundColor(AppTheme.muted)
                }
                claudeModelMappingGrid
                if proxyMode == "localProxy" {
                    claudeReasoningCompatibility
                }
            } else {
                codexModelCatalogEditor
            }

        }
        .padding(14)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(mappingClientColor.opacity(0.35), lineWidth: 1.5))
    }

    private var mappingClientColor: Color { selectedMappingClient.tint }

    private var claudeReasoningCompatibility: some View {
        DisclosureGroup("思考等级兼容") {
            VStack(alignment: .leading, spacing: 10) {
                Text("将 Claude 指定的思考等级转为上游的 reasoning_effort。未指定时使用上游默认值。")
                    .font(.caption)
                    .foregroundColor(AppTheme.muted)
                ForEach($modelMappings) { $mapping in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mapping.role == "Subagent" ? "Subagent（兜底）" : mapping.displayName.isEmpty ? mapping.role : mapping.displayName)
                                .font(.system(size: 12, weight: .medium))
                            if !mapping.requestModel.isEmpty {
                                Text(mapping.requestModel)
                                    .font(.caption)
                                    .foregroundColor(AppTheme.muted)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Picker("思考等级兼容 · \(mapping.role)", selection: $mapping.mapReasoningEffort) {
                            Text(mapping.mapsReasoningEffortByDefault ? "自动（开启）" : "自动（关闭）")
                                .tag(nil as Bool?)
                            Text("开启").tag(true as Bool?)
                            Text("关闭").tag(false as Bool?)
                        }
                        .labelsHidden()
                        .frame(width: 120)
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.system(size: 12, weight: .semibold))
    }

    // Plain HStack rows rather than a Grid: Grid sizes every column to its
    // content, which left the request-model field narrow with dead space at
    // the trailing edge. Here that field is the only flexible cell, so it
    // absorbs whatever width the card has left.
    // Fixed side columns, so the one flexible cell (the request model field)
    // keeps every point the card has left instead of splitting it evenly
    // with another flexible column.
    private let mappingDisplayNameWidth: CGFloat = 180
    private let mappingOneMillionWidth: CGFloat = 46

    private var hasCustomMapping: Bool {
        modelMappings.contains(where: \.isCustom)
    }

    private var claudeModelMappingGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                mappingHeader("模型角色", width: 90)
                mappingHeader("显示名称", width: mappingDisplayNameWidth)
                mappingHeader("实际请求模型")
                    .frame(maxWidth: .infinity, alignment: .leading)
                mappingHeader("1M", width: mappingOneMillionWidth)
                    .help("声明该模型支持 1M 上下文")
                if hasCustomMapping {
                    Color.clear.frame(width: 24, height: 1)
                }
            }

            ForEach($modelMappings) { $mapping in
                HStack(spacing: 10) {
                    Text(mapping.role)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(AppTheme.inkSecondary)
                        .padding(.horizontal, 10)
                        .frame(width: 90, alignment: .leading)
                        .frame(minHeight: 34, alignment: .leading)
                        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppTheme.border, lineWidth: 1))

                    if mapping.role == "Subagent" {
                        Text("不显示在模型菜单")
                            .font(.system(size: 12))
                            .foregroundColor(AppTheme.muted)
                            .padding(.horizontal, 10)
                            .frame(width: mappingDisplayNameWidth, alignment: .leading)
                            .frame(minHeight: 34, alignment: .leading)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppTheme.border, lineWidth: 1))
                    } else {
                        TextField("模型显示名称", text: $mapping.displayName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                            .controlSize(.large)
                            .frame(width: mappingDisplayNameWidth)
                    }

                    HStack(spacing: 6) {
                        TextField("上游模型 ID", text: $mapping.requestModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                            .controlSize(.large)
                            .frame(minWidth: 120, maxWidth: .infinity)
                        fetchedModelMenu($mapping.requestModel)
                    }
                    .frame(maxWidth: .infinity)

                    Toggle("1M", isOn: $mapping.supportsOneMillion)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                        .frame(width: mappingOneMillionWidth, alignment: .leading)

                    if hasCustomMapping {
                        if mapping.isCustom {
                            Button(action: { removeCustomMapping(role: mapping.role) }) {
                                Image(systemName: "minus.circle")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(AppTheme.danger)
                            }
                            .buttonStyle(.plain)
                            .frame(width: 24)
                            .help("删除该映射")
                        } else {
                            Color.clear.frame(width: 24, height: 1)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var codexModelCatalogEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    mappingHeader("菜单显示名")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    mappingHeader("实际请求模型")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(width: 24)
                }

                ForEach($codexCatalogModels) { $model in
                    HStack(spacing: 8) {
                        TextField("菜单显示名", text: $model.displayName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                            .controlSize(.large)
                            .frame(minWidth: 100, maxWidth: .infinity)
                        HStack(spacing: 4) {
                            TextField("实际请求模型", text: $model.requestModel)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                                .controlSize(.large)
                                .frame(minWidth: 88, maxWidth: .infinity)
                            fetchedModelMenu($model.requestModel)
                        }
                        .frame(minWidth: 116, maxWidth: .infinity)

                        Button(action: { removeCodexCatalogModel(id: model.id) }) {
                            Image(systemName: "trash")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(codexCatalogModels.count <= 1 ? AppTheme.muted : AppTheme.danger)
                        }
                        .buttonStyle(.plain)
                        .frame(width: 24)
                        .disabled(codexCatalogModels.count <= 1)
                        .help(codexCatalogModels.count <= 1 ? "目录至少保留一个模型" : "删除该模型目录项")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !modelFetchMessage.isEmpty {
                Text(modelFetchMessage)
                    .font(.system(size: 10))
                    .foregroundColor(modelFetchMessage.hasPrefix("获取失败") ? AppTheme.danger : AppTheme.muted)
            }
        }
    }

    private func fetchedModelMenu(_ text: Binding<String>) -> some View {
        Menu {
            ForEach(fetchedModelNames, id: \.self) { name in
                Button(name) { text.wrappedValue = name }
            }
        } label: {
            Image(systemName: "chevron.down.circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(fetchedModelNames.isEmpty ? AppTheme.border : AppTheme.muted)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 22)
        .disabled(fetchedModelNames.isEmpty)
        .help(fetchedModelNames.isEmpty ? "点击「获取模型列表」后可选择" : "从已获取的上游模型列表中选择")
    }

    private func mappingHeader(_ title: String, width: CGFloat? = nil) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(AppTheme.muted)
            .frame(width: width, alignment: .leading)
    }

    private func defaultModelMappings(upstreamModel: String) -> [ModelMapping] {
        ModelMapping.roles.map { role in
            ModelMapping(
                role: role,
                displayName: role == "Subagent" ? "" : (ConfigProfile.defaultRoleDisplayNames[role] ?? ""),
                requestModel: upstreamModel,
                supportsOneMillion: false
            )
        }
    }

    private func addCustomMapping() {
        var index = 1
        while modelMappings.contains(where: { $0.role == "自定义 \(index)" }) { index += 1 }
        let fallback = modelMappings.first(where: { $0.role == "Subagent" })?.requestModel ?? modelName
        modelMappings.append(
            ModelMapping(
                role: "自定义 \(index)",
                displayName: "",
                requestModel: fallback.trimmingCharacters(in: .whitespacesAndNewlines),
                supportsOneMillion: false
            )
        )
    }

    private func removeCustomMapping(role: String) {
        modelMappings.removeAll { $0.role == role }
    }

    private func addCodexExtraMapping() {
        codexExtraMappings.append(
            CodexModelMapping(
                id: UUID(),
                localModel: "",
                requestModel: codexRequestModel.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
    }

    private func removeCodexExtraMapping(id: UUID) {
        codexExtraMappings.removeAll { $0.id == id }
    }

    private func addCodexCatalogModel() {
        codexCatalogModels.append(CodexCatalogModel(
            id: UUID(),
            displayName: "",
            requestModel: ""
        ))
    }

    private func removeCodexCatalogModel(id: UUID) {
        guard codexCatalogModels.count > 1 else { return }
        codexCatalogModels.removeAll { $0.id == id }
    }

    // One-click only retargets the right column. The left column is either our
    // own aliases (Claude) or the client's wire IDs (Codex); collapsing it into
    // an upstream name would destroy the menu entries and routing keys.
    private func applyOneClickModelMapping() {
        guard let suggestedModel = fetchedModelNames.first else { return }
        if selectedMappingClient == .claude {
            for index in modelMappings.indices {
                modelMappings[index].requestModel = suggestedModel
            }
            modelFetchMessage = "已将 Claude 所有映射的上游设置为 \(suggestedModel)"
        } else {
            codexRequestModel = suggestedModel
            for index in codexExtraMappings.indices {
                codexExtraMappings[index].requestModel = suggestedModel
            }
            modelFetchMessage = "已将 Codex 所有映射的上游设置为 \(suggestedModel)"
        }
    }

    // /v1/models is an OpenAI-protocol route: gateways serve it on their
    // OpenAI-compatible base, while the Anthropic-compatible base usually has
    // no such route. Try the OpenAI side first and fall back to the Anthropic
    // side (the real Anthropic API serves /v1/models too, but only with the
    // anthropic-version header). The result describes the upstream, so both
    // client tabs share one fetched list.
    private func fetchModelList() {
        var candidates: [(endpoint: URL, anthropic: Bool)] = []
        if proxyMode == "ccSwitch" {
            if let endpoint = modelsEndpoint(from: ccSwitchUrl) {
                candidates.append((endpoint, false))
            }
        } else {
            var seen = Set<String>()
            for (rawBaseUrl, anthropic) in [(codexApiBaseUrl, false), (claudeApiBaseUrl, true)] {
                guard let endpoint = modelsEndpoint(from: rawBaseUrl),
                      seen.insert(endpoint.absoluteString).inserted else { continue }
                candidates.append((endpoint, anthropic))
            }
        }
        guard !candidates.isEmpty else {
            modelFetchMessage = "获取失败：请先填写有效的模型服务地址"
            return
        }

        isFetchingModels = true
        modelFetchMessage = ""
        let enteredKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = proxyMode == "ccSwitch"
            ? ""
            : (enteredKey.isEmpty ? (profile.map { manager.apiKey(for: $0) } ?? "") : enteredKey)
        let scheme = authScheme
        Task {
            do {
                let names = try await fetchUpstreamModelNames(candidates, key: key, scheme: scheme)
                await MainActor.run {
                    fetchedModelNames = names
                    modelFetchMessage = "读取完成：找到 \(names.count) 个模型，可从右侧下拉选择；配置未修改。"
                    isFetchingModels = false
                }
            } catch {
                await MainActor.run {
                    modelFetchMessage = "获取失败：\(error.localizedDescription)"
                    isFetchingModels = false
                }
            }
        }
    }

    private func fetchUpstreamModelNames(
        _ candidates: [(endpoint: URL, anthropic: Bool)],
        key: String,
        scheme: String
    ) async throws -> [String] {
        var lastError: Error = URLError(.cannotParseResponse)
        for candidate in candidates {
            var request = URLRequest(url: candidate.endpoint)
            request.timeoutInterval = 30
            if !key.isEmpty {
                if scheme == "x-api-key" {
                    request.setValue(key, forHTTPHeaderField: "x-api-key")
                } else if scheme == "anthropic-api-key" {
                    request.setValue(key, forHTTPHeaderField: "anthropic-api-key")
                } else {
                    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                }
            }
            if candidate.anthropic {
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse,
                      (200..<300).contains(httpResponse.statusCode) else {
                    lastError = URLError(.badServerResponse)
                    continue
                }
                let object = try JSONSerialization.jsonObject(with: data)
                let dictionary = object as? [String: Any]
                let entries = dictionary?["data"] as? [[String: Any]] ?? []
                let names = entries.compactMap { $0["id"] as? String }
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .reduce(into: [String]()) { result, name in
                        if !result.contains(name) { result.append(name) }
                    }
                guard !names.isEmpty else {
                    lastError = URLError(.cannotParseResponse)
                    continue
                }
                return names
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func modelsEndpoint(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed), components.host != nil else { return nil }
        var path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix("models") {
            // Keep an explicitly configured models endpoint.
        } else if path.hasSuffix("v1") {
            path += "/models"
        } else {
            path += path.isEmpty ? "v1/models" : "/v1/models"
        }
        components.path = "/" + path
        return components.url
    }

    private var apiKeyField: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel("API Key")
            HStack {
                Group {
                    if showApiKey {
                        TextField("sk-...", text: $apiKey)
                    } else {
                        SecureField("sk-...", text: $apiKey)
                    }
                }
                .textFieldStyle(.roundedBorder)

                Button(action: toggleApiKeyVisibility) {
                    Image(systemName: showApiKey ? "eye.slash" : "eye")
                        .foregroundColor(AppTheme.muted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(showApiKey ? "隐藏 API Key" : "显示 API Key")
            }
            Text(profile == nil ? "密钥会安全保存到 macOS Keychain。" : "留空不会修改已保存密钥；只有显示密钥、获取模型或启动实例时才会读取 Keychain。")
                .font(.system(size: 10))
                .foregroundColor(AppTheme.muted)
        }
    }

    private func toggleApiKeyVisibility() {
        if !showApiKey, apiKey.isEmpty, let profile {
            apiKey = manager.apiKey(for: profile)
            // Revealing the stored key is not an edit; sync the snapshot so
            // the save button does not light up just from displaying it.
            if var snapshot = savedDraft {
                snapshot.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                savedDraft = snapshot
            }
        }
        showApiKey.toggle()
    }

    private var authSchemeField: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel("上游认证方式")
            Picker("", selection: $authScheme) {
                Text("Bearer").tag("bearer")
                if proxyMode == "localProxy" {
                    Text("x-api-key").tag("x-api-key")
                    Text("anthropic-api-key").tag("anthropic-api-key")
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var proxyPortField: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel("本地代理端口")
            HStack {
                Text("Claude")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(AppTheme.inkSecondary)
                TextField("3456", text: $claudeProxyPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 84)
                Text("Codex")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(AppTheme.inkSecondary)
                TextField("3460", text: $codexProxyPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 84)
                Spacer()
            }
            Text("共享同一套推理配置，两个运行实例使用独立本地端口。")
                .font(.system(size: 11))
                .foregroundColor(AppTheme.muted)
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(AppTheme.inkSecondary)
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button(action: save) {
                Label(saveButtonTitle, systemImage: showSavedFeedback ? "checkmark.circle.fill" : "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(saveButtonForeground)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(saveButtonBackground, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .animation(.easeInOut(duration: 0.18), value: canSave)
            .animation(.easeInOut(duration: 0.18), value: showSavedFeedback)
            .help(canSave ? (isNew ? "保存新配置" : "保存修改") : "没有未保存的修改")

            if !isNew, let profile = profile {
                profileActions(profile)
            }
        }
    }

    private var saveButtonTitle: String {
        if showSavedFeedback { return "已保存" }
        return isNew ? "创建配置" : "保存配置"
    }

    private var saveButtonForeground: Color {
        if showSavedFeedback { return AppTheme.success }
        return canSave ? AppTheme.surface : AppTheme.muted
    }

    private var saveButtonBackground: Color {
        if showSavedFeedback { return AppTheme.success.opacity(0.14) }
        return canSave ? AppTheme.ink : AppTheme.border
    }

    // The save button stays highlighted only while the form differs from the
    // last loaded/saved state; a brand-new profile is always savable.
    private var canSave: Bool {
        if isNew { return true }
        guard let snapshot = savedDraft else { return false }
        if draftProfile != snapshot { return true }
        // Proxy ports are global settings rather than profile fields, so
        // compare them against the manager's live values.
        guard proxyMode == "localProxy" else { return false }
        if let claudePort = Int(claudeProxyPort), claudePort > 1024, claudePort < 65535, claudePort != manager.proxyPort {
            return true
        }
        if let codexPort = Int(codexProxyPort), codexPort > 1024, codexPort < 65535, codexPort != manager.codexProxyPort {
            return true
        }
        return false
    }

    private func profileActions(_ profile: ConfigProfile) -> some View {
        let isCurrent = manager.sharedActiveProfileId == profile.id
        return HStack(spacing: 10) {
            Button(action: { manager.activateProfile(id: profile.id) }) {
                Label(isCurrent ? "当前配置" : "设为当前",
                      systemImage: isCurrent ? "checkmark.circle.fill" : "arrow.left.arrow.right.circle")
            }
            .buttonStyle(.bordered)
            .disabled(isCurrent || canSave)
            .help(canSave ? "请先保存修改" : "将此配置用于下次启动")

            Button(action: { manager.duplicateProfile(id: profile.id) }) {
                Label("复制", systemImage: "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(AppTheme.inkSecondary)
                    .frame(minHeight: 32)
            }
            .buttonStyle(.plain)

            Button(action: { manager.deleteProfile(id: profile.id) }) {
                Label("删除", systemImage: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(AppTheme.danger)
                    .frame(minHeight: 32)
            }
            .buttonStyle(.plain)
            .disabled(manager.sharedProfiles.count <= 1)
        }
    }

    private func loadProfile() {
        if let p = profile {
            name = p.name
            claudeApiBaseUrl = p.effectiveClaudeApiBaseUrl
            codexApiBaseUrl = p.effectiveCodexApiBaseUrl
            // Browsing profiles must not trigger a Keychain authorization
            // prompt. Blank means "keep the saved key" until an explicit
            // reveal, fetch, or launch action needs the credential.
            apiKey = p.effectiveApiKey
            showApiKey = false
            authScheme = p.effectiveAuthScheme
            modelName = p.effectiveUpstreamModel
            modelMappings = p.effectiveModelMappings
            codexDisplayName = p.effectiveCodexDisplayName
            codexRequestModel = p.effectiveCodexRequestModel
            codexExtraMappings = p.effectiveCodexExtraMappings
            codexCatalogModels = p.effectiveCodexModelCatalog
            fetchedModelNames = []
            modelFetchMessage = ""
            allowedHosts = p.allowedHosts
            proxyMode = p.effectiveProxyMode
            ccSwitchUrl = p.effectiveCcSwitchUrl
        } else {
            name = ""
            claudeApiBaseUrl = ""
            codexApiBaseUrl = ""
            apiKey = ""
            showApiKey = false
            authScheme = "bearer"
            // A new profile has no idea which upstream model IDs the provider
            // offers, so the request-model fields stay blank for the user.
            modelName = ""
            modelMappings = defaultModelMappings(upstreamModel: "")
            codexDisplayName = ""
            codexRequestModel = ""
            codexExtraMappings = []
            codexCatalogModels = [CodexCatalogModel(
                id: UUID(),
                displayName: "",
                requestModel: ""
            )]
            fetchedModelNames = []
            modelFetchMessage = ""
            allowedHosts = "*"
            proxyMode = "localProxy"
            ccSwitchUrl = ConfigProfile.defaultCcSwitchUrl
        }
        claudeProxyPort = String(manager.proxyPort)
        codexProxyPort = String(manager.codexProxyPort)
        showAdvanced = !isNew && advancedDiffersFromDefaults
        savedDraft = draftProfile
        showSavedFeedback = false
    }

    private func save() {
        guard !manager.profilesReadOnly else { return }
        // Update global proxy port if changed (only relevant for localProxy mode)
        if proxyMode == "localProxy" {
            if let newClaudePort = Int(claudeProxyPort), newClaudePort > 1024 && newClaudePort < 65535, newClaudePort != manager.proxyPort {
                manager.setProxyPort(newClaudePort, for: .claude)
            }
            if let newCodexPort = Int(codexProxyPort), newCodexPort > 1024 && newCodexPort < 65535, newCodexPort != manager.codexProxyPort {
                manager.setProxyPort(newCodexPort, for: .codex)
            }
        }

        let updated = draftProfile
        onSave(updated)

        // New profiles swap the editor for the created profile, so only an
        // in-place update needs the snapshot refresh and success feedback.
        guard !isNew, manager.profileWarning == nil else { return }
        savedDraft = updated
        flashSavedFeedback()
    }

    private func flashSavedFeedback() {
        showSavedFeedback = true
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            await MainActor.run { showSavedFeedback = false }
        }
    }

    // Normalized form state, identical to what save() persists. Comparing it
    // against the load/save-time snapshot drives the save button highlight.
    private var draftProfile: ConfigProfile {
        let normalizedMappings = modelMappings.compactMap { mapping -> ModelMapping? in
            var normalized = mapping
            normalized.displayName = mapping.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.requestModel = mapping.requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.requestModel.isEmpty { normalized.requestModel = ConfigProfile.defaultUpstreamModel }
            if normalized.role == "Subagent" { normalized.displayName = "" }
            // A custom row without an alias would never show in Claude's menu
            // nor match a request, so drop it instead of storing dead weight.
            if normalized.isCustom && normalized.displayName.isEmpty { return nil }
            return normalized
        }
        let directModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackModel = proxyMode == "direct"
            ? directModel
            : (normalizedMappings.first(where: { $0.role == "Subagent" })?.requestModel ?? directModel)
        let visibleMappingNames = normalizedMappings
            .filter { $0.role != "Subagent" && !$0.displayName.isEmpty }
            .map(\.displayName)
            .joined(separator: ", ")
        let normalizedCodexDisplayName = codexDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCodexRequestModel = codexRequestModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalCodexRequestModel = normalizedCodexRequestModel.isEmpty ? ConfigProfile.defaultUpstreamModel : normalizedCodexRequestModel
        var seenCodexLocals = Set(normalizedCodexDisplayName.isEmpty ? [] : [normalizedCodexDisplayName])
        let normalizedCodexExtras = codexExtraMappings.compactMap { mapping -> CodexModelMapping? in
            let localModel = mapping.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !localModel.isEmpty, seenCodexLocals.insert(localModel).inserted else { return nil }
            var normalized = mapping
            normalized.localModel = localModel
            normalized.requestModel = mapping.requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.requestModel.isEmpty { normalized.requestModel = finalCodexRequestModel }
            // Routing a built-in to the primary upstream is exactly what the
            // proxy fallback already does, so don't store the no-op row.
            if normalized.requestModel == finalCodexRequestModel { return nil }
            return normalized
        }
        var seenCodexModelIDs = Set<String>()
        let normalizedCodexCatalog = codexCatalogModels.compactMap { model -> CodexCatalogModel? in
            let displayName = model.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestModel = model.requestModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !requestModel.isEmpty && !seenCodexModelIDs.insert(requestModel).inserted { return nil }
            var normalized = model
            normalized.displayName = displayName
            normalized.requestModel = requestModel
            return normalized
        }
        let primaryCodexModel = normalizedCodexCatalog.first(where: {
            !$0.displayName.isEmpty && !$0.requestModel.isEmpty
        })
        let effectiveLegacyDisplayName = primaryCodexModel?.displayName ?? normalizedCodexDisplayName
        let effectiveLegacyRequestModel = primaryCodexModel?.requestModel ?? finalCodexRequestModel

        return ConfigProfile(
            id: profile?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名配置" : name.trimmingCharacters(in: .whitespacesAndNewlines),
            // Keep Claude's endpoint in the legacy field so older builds can
            // still open a newly saved profile.
            apiBaseUrl: claudeApiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            authScheme: authScheme,
            modelName: fallbackModel.isEmpty ? ConfigProfile.defaultUpstreamModel : fallbackModel,
            modelMappingNames: visibleMappingNames,
            modelMappings: normalizedMappings,
            codexDisplayName: effectiveLegacyDisplayName.isEmpty ? effectiveLegacyRequestModel : effectiveLegacyDisplayName,
            codexRequestModel: effectiveLegacyRequestModel,
            codexExtraMappings: normalizedCodexExtras.isEmpty ? nil : normalizedCodexExtras,
            codexModelCatalog: normalizedCodexCatalog,
            allowedHosts: allowedHosts.trimmingCharacters(in: .whitespacesAndNewlines),
            proxyMode: proxyMode,
            ccSwitchUrl: ccSwitchUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            claudeApiBaseUrl: claudeApiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            codexApiBaseUrl: codexApiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            client: nil
        )
    }
}

// MARK: - Config Field

struct ConfigField: View {
    let title: String
    let prompt: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(AppTheme.inkSecondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .controlSize(.large)
        }
    }
}

// MARK: - Info Row

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label + ":")
                .foregroundColor(.secondary)
                .frame(width: 80, alignment: .trailing)
            Text(value)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .font(.system(size: 12))
    }
}

// MARK: - About Tab

struct AboutTab: View {
    @ObservedObject var updateManager: AppUpdateManager
    private let authorURL = URL(string: "https://www.xiaohongshu.com/user/profile/588f4a595e87e7481d7b0c75")!
    private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    private let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    private let releaseTime = Bundle.main.object(forInfoDictionaryKey: "ClaudeDualReleaseTime") as? String ?? "-"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(
                    eyebrow: "应用信息",
                    title: "关于 ClaudexDual",
                    subtitle: "统一管理 Claude 与 Codex 隔离实例的第三方模型工具"
                ) {
                    EmptyView()
                }

                VStack(spacing: 18) {
                    ZStack {
                        Circle()
                            .fill(AppTheme.accent.opacity(0.10))
                            .frame(width: 112, height: 112)
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 78, height: 78)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    VStack(spacing: 6) {
                        Text("ClaudexDual")
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                        Text("让 Claude 与 Codex 自由连接你的模型服务")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }

                    VStack(spacing: 0) {
                    AboutInfoRow(label: "版本", value: "\(appVersion) (\(buildNumber))")
                    Divider()
                    AboutInfoRow(label: "发布时间", value: releaseTime)
                    Divider()
                    AboutInfoRow(label: "作者", value: "赛脖古")
                    Divider()
                    AboutInfoRow(label: "数据目录", value: "~/Library/Application Support/ClaudeDual")
                    Divider()
                    HStack {
                        Text("小红书")
                            .foregroundColor(.secondary)
                            .frame(width: 86, alignment: .leading)
                        Link("赛脖古主页", destination: authorURL)
                            .foregroundColor(AppTheme.accent)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
                    .appCard(cornerRadius: 10)
                    .frame(maxWidth: 520)

                    UpdateStatusCard(updateManager: updateManager)
                        .frame(maxWidth: 520)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .padding(28)
        }
        .pageContent()
    }
}

struct UpdateStatusCard: View {
    @ObservedObject var updateManager: AppUpdateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: statusIcon)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(statusColor)

                VStack(alignment: .leading, spacing: 3) {
                    Text("在线升级")
                        .font(.system(size: 14, weight: .bold))
                    Text(updateManager.statusMessage)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer()

                if updateManager.isChecking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("检查更新") {
                        Task { _ = await updateManager.checkForUpdates() }
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let errorMessage = updateManager.errorMessage {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.danger)
                    Spacer()
                    Button("打开 Releases", action: updateManager.openReleasePage)
                        .buttonStyle(.link)
                }
            }

            if let release = updateManager.availableRelease {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(release.title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(release.notes)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(5)
                        .textSelection(.enabled)
                }

                HStack {
                    Button("查看 Release", action: updateManager.openReleasePage)
                        .buttonStyle(.link)
                    Spacer()
                    Button {
                        Task { await updateManager.downloadAvailableUpdate() }
                    } label: {
                        if updateManager.isDownloading || updateManager.isInstalling {
                            HStack(spacing: 7) {
                                ProgressView().controlSize(.small)
                                Text(updateManager.isInstalling ? "正在安装…" : "正在下载…")
                            }
                        } else {
                            Label("下载升级包", systemImage: "arrow.down.circle")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(updateManager.isDownloading || updateManager.isInstalling)
                }
            }

            if let installerURL = updateManager.downloadedInstallerURL {
                Divider()
                HStack {
                    Label("已通过 SHA-256 校验", systemImage: "checkmark.seal.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(AppTheme.success)
                    Spacer()
                    Button("重新打开") {
                        NSWorkspace.shared.open(installerURL)
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .padding(16)
        .appCard(cornerRadius: 10)
    }

    private var statusIcon: String {
        if updateManager.errorMessage != nil { return "exclamationmark.triangle.fill" }
        return updateManager.availableRelease == nil ? "checkmark.shield.fill" : "arrow.down.circle.fill"
    }

    private var statusColor: Color {
        if updateManager.errorMessage != nil { return AppTheme.warning }
        return updateManager.availableRelease == nil ? AppTheme.success : AppTheme.accent
    }
}

struct UpdateAvailableSheet: View {
    @ObservedObject var updateManager: AppUpdateManager
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundColor(AppTheme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("发现 ClaudexDual 新版本")
                        .font(.system(size: 20, weight: .bold))
                    Text(versionSummary)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            if let release = updateManager.availableRelease {
                ScrollView {
                    Text(release.notes)
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 180)
                .padding(12)
                .background(AppTheme.surfaceSoft, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppTheme.border, lineWidth: 1))
            }

            if let errorMessage = updateManager.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(AppTheme.danger)
            } else {
                Text("下载后会校验大小与 SHA-256，随后自动替换应用并重新启动，无需手动拖拽。若自动安装失败，会打开安装包供手动升级。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            HStack {
                Button("稍后") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("查看 Release", action: updateManager.openReleasePage)
                    .buttonStyle(.link)
                Spacer()
                Button {
                    Task { await updateManager.downloadAvailableUpdate() }
                } label: {
                    if updateManager.isDownloading || updateManager.isInstalling {
                        HStack(spacing: 7) {
                            ProgressView().controlSize(.small)
                            Text(updateManager.isInstalling ? "正在安装…" : "正在下载…")
                        }
                    } else {
                        Label("下载并安装", systemImage: "arrow.down.circle")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(updateManager.isDownloading || updateManager.isInstalling)
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    private var versionSummary: String {
        guard let release = updateManager.availableRelease else { return "" }
        return "当前 v\(updateManager.currentVersion) · 最新 \(release.tagName)"
    }
}

struct AboutInfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundColor(.secondary)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - Logs Tab

struct LogsTab: View {
    @ObservedObject var manager: ClaudexDualManager

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PageHeader(
                client: manager.selectedClient,
                eyebrow: manager.selectedClient.desktopTitle,
                title: "\(manager.selectedClient.title) 运行日志",
                subtitle: "追踪实例启动、配置写入与代理服务事件"
            ) {
                HStack(spacing: 9) {
                    Text("\(manager.selectedLogs.count) 条记录")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AppTheme.surface, in: Capsule())

                    Button(action: manager.clearLogs) {
                        Label("清空", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .disabled(manager.selectedLogs.isEmpty)
                }
            }

            if manager.selectedLogs.isEmpty {
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(manager.selectedClient.tint.opacity(0.08))
                        Image(systemName: "text.page.badge.magnifyingglass")
                            .font(.system(size: 25, weight: .medium))
                            .foregroundColor(manager.selectedClient.tint.opacity(0.72))
                    }
                    .frame(width: 62, height: 62)

                    Text("暂无运行日志")
                        .font(.system(size: 15, weight: .semibold))
                    Text("启动实例或修改配置后，相关事件会显示在这里")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .appCard()
            } else {
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(Array(manager.selectedLogs.enumerated()), id: \.element.id) { index, entry in
                            LogRow(entry: entry, index: index, tint: manager.selectedClient.tint)
                        }
                    }
                    .padding(10)
                }
                .appCard()
            }
        }
        .padding(28)
        .pageContent()
    }
}

struct LogRow: View {
    let entry: LogEntry
    let index: Int
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(entry.type.color.opacity(0.12))
                Image(systemName: entry.type.icon)
                    .foregroundColor(entry.type.color)
                    .font(.system(size: 11, weight: .semibold))
            }
            .frame(width: 28, height: 28)

            Text(entry.time)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 58, alignment: .leading)
                .padding(.top, 7)

            Text(entry.message)
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 5)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(index.isMultiple(of: 2) ? tint.opacity(0.035) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
    }
}
