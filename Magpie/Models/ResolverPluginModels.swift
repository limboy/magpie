import Foundation

/// Manifest loaded from `plugin.json` (or `manifest.json`) inside a resolver plugin folder.
nonisolated struct PluginManifest: Codable, Hashable, Sendable {
    struct Permissions: Codable, Hashable, Sendable {
        var network: [String]
        var process: [String]

        init(network: [String] = [], process: [String] = []) {
            self.network = network
            self.process = process
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            network = try container.decodeIfPresent([String].self, forKey: .network) ?? []
            if let list = try? container.decodeIfPresent([String].self, forKey: .process) {
                process = list
            } else if let all = try? container.decodeIfPresent(Bool.self, forKey: .process), all {
                process = ["*"]
            } else {
                process = []
            }
        }
    }

    struct RequestHeaderRule: Codable, Hashable, Sendable {
        var hosts: [String]
        var kinds: [String]?
        var headers: [String: String]

        init(hosts: [String] = [], kinds: [String]? = nil, headers: [String: String] = [:]) {
            self.hosts = hosts
            self.kinds = kinds
            self.headers = headers
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hosts = try container.decodeIfPresent([String].self, forKey: .hosts) ?? []
            kinds = try container.decodeIfPresent([String].self, forKey: .kinds)
            headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        }
    }

    struct SettingOption: Codable, Hashable, Sendable {
        var value: String
        var label: String
    }

    struct SettingField: Codable, Hashable, Sendable, Identifiable {
        var key: String
        var label: String
        var type: String?
        var help: String?
        var link: String?
        var options: [SettingOption]?

        var id: String { key }
        var controlKind: ControlKind {
            switch type?.lowercased() {
            case "password": .password
            case "boolean": .boolean
            case "select":
                if let options, !options.isEmpty { .select(options) } else { .text }
            default: .text
            }
        }

        enum ControlKind: Hashable, Sendable {
            case text
            case password
            case boolean
            case select([SettingOption])
        }
    }

    var id: String
    var name: String
    var version: String
    var main: String
    var description: String?
    var permissions: Permissions
    /// Commands from `permissions.process` the plugin can do without.
    var optionalCommands: [String]
    var requestHeaders: [RequestHeaderRule]
    var settings: [SettingField]

    init(
        id: String,
        name: String,
        version: String = "1.0.0",
        main: String = "index.js",
        description: String? = nil,
        permissions: Permissions = Permissions(),
        optionalCommands: [String] = [],
        requestHeaders: [RequestHeaderRule] = [],
        settings: [SettingField] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.main = main
        self.description = description
        self.permissions = permissions
        self.optionalCommands = optionalCommands
        self.requestHeaders = requestHeaders
        self.settings = settings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? id
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        main = try container.decodeIfPresent(String.self, forKey: .main) ?? "index.js"
        description = try container.decodeIfPresent(String.self, forKey: .description)
        permissions = try container.decodeIfPresent(Permissions.self, forKey: .permissions) ?? Permissions()
        optionalCommands = try container.decodeIfPresent([String].self, forKey: .optionalCommands) ?? []
        requestHeaders = try container.decodeIfPresent([RequestHeaderRule].self, forKey: .requestHeaders) ?? []
        settings = try container.decodeIfPresent([SettingField].self, forKey: .settings) ?? []
    }
}

/// Persisted user configuration and plugin-private storage for one installed plugin.
nonisolated struct PluginStateRecord: Codable, Hashable, Sendable {
    var enabled: Bool
    var allowProcess: Bool
    var settings: [String: String]
    var storage: [String: String]

    init(
        enabled: Bool = true,
        allowProcess: Bool = false,
        settings: [String: String] = [:],
        storage: [String: String] = [:]
    ) {
        self.enabled = enabled
        self.allowProcess = allowProcess
        self.settings = settings
        self.storage = storage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        allowProcess = try container.decodeIfPresent(Bool.self, forKey: .allowProcess) ?? false
        settings = try container.decodeIfPresent([String: String].self, forKey: .settings) ?? [:]
        storage = try container.decodeIfPresent([String: String].self, forKey: .storage) ?? [:]
    }
}

/// Discovered plugin on disk together with its current load status.
nonisolated struct InstalledPlugin: Identifiable, Hashable, Sendable {
    let manifest: PluginManifest
    let directoryURL: URL
    let isBundled: Bool
    var state: PluginStateRecord
    var loadError: String?

    var id: String { manifest.id }
    var requestsProcessPermission: Bool { !manifest.permissions.process.isEmpty }
    var requestsWildcardNetwork: Bool { manifest.permissions.network.contains("*") }
}

/// User-facing representation of a selectable Radio music source.
/// Backed either by the built-in preview resolver or a bundled/internal JS resolver.
nonisolated struct MusicSource: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let symbol: String
    let isPreviewOnly: Bool
    let settings: [PluginManifest.SettingField]
    let missingDependency: String?
    let loadError: String?
}

nonisolated enum PluginHostError: LocalizedError, Sendable {
    case invalidManifest(String)
    case entryFileNotFound(String)
    case networkPermissionDenied(String)
    case processPermissionDenied(String)
    case scriptError(String)
    case timeout(String)
    case invalidReturnValue(String)

    var errorDescription: String? {
        switch self {
        case .invalidManifest(let msg): "Invalid plugin manifest: \(msg)"
        case .entryFileNotFound(let name): "Plugin entry file not found: \(name)"
        case .networkPermissionDenied(let host): "Network access denied for host: \(host)"
        case .processPermissionDenied(let cmd): "Command execution not allowed: \(cmd)"
        case .scriptError(let msg): "Plugin error: \(msg)"
        case .timeout(let op): "Plugin timed out during \(op)"
        case .invalidReturnValue(let msg): "Invalid plugin response: \(msg)"
        }
    }
}

/// Evaluates network/process allowlists and `requestHeaders` template rules.
nonisolated enum PluginPolicy {
    static func isHostAllowed(
        _ host: String?,
        patterns: [String],
        settings: [String: String]
    ) -> Bool {
        guard let rawHost = host?.lowercased(), !rawHost.isEmpty else { return false }
        for rawPattern in patterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "*" { return true }
            let resolved = resolveHostPattern(trimmed, settings: settings)
            guard let pattern = resolved?.lowercased(), !pattern.isEmpty else { continue }
            if pattern == rawHost { return true }
            if pattern.hasPrefix("*.") {
                let suffix = String(pattern.dropFirst(1)) // ".example.com"
                let bare = String(pattern.dropFirst(2))   // "example.com"
                if rawHost == bare || rawHost.hasSuffix(suffix) { return true }
            }
        }
        return false
    }

    static func resolveHostPattern(_ pattern: String, settings: [String: String]) -> String? {
        if pattern.hasPrefix("{setting:"), pattern.hasSuffix("}") {
            let key = String(pattern.dropFirst("{setting:".count).dropLast())
            guard let raw = settings[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            if let url = URL(string: raw), let host = url.host { return host }
            if let url = URL(string: "https://\(raw)"), let host = url.host { return host }
            return nil
        }
        return pattern
    }

    static func isCommandAllowed(_ command: String, patterns: [String]) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("..") else { return false }
        for pattern in patterns {
            if pattern == "*" { return true }
            if pattern == trimmed { return true }
            if !pattern.contains("/"), !trimmed.contains("/"), wildcardMatch(trimmed, pattern: pattern) {
                return true
            }
            if pattern.contains("/"), trimmed.contains("/"), wildcardMatch(trimmed, pattern: pattern) {
                return true
            }
        }
        return false
    }

    /// Evaluates manifest `requestHeaders` for an outbound image or audio URL.
    static func requestHeaders(
        for url: URL,
        kind: String,
        manifest: PluginManifest,
        settings: [String: String],
        storage: [String: String]
    ) -> [String: String] {
        guard isHostAllowed(url.host, patterns: manifest.permissions.network, settings: settings) else {
            return [:]
        }
        var result: [String: String] = [:]
        for rule in manifest.requestHeaders {
            if let kinds = rule.kinds, !kinds.isEmpty, !kinds.contains(kind) { continue }
            // Wildcard `*` is intentionally disallowed in requestHeaders to avoid leaking tokens.
            let safeHosts = rule.hosts.filter { $0.trimmingCharacters(in: .whitespaces) != "*" }
            guard isHostAllowed(url.host, patterns: safeHosts, settings: settings) else { continue }
            for (headerName, template) in rule.headers {
                if let value = interpolate(template, settings: settings, storage: storage) {
                    result[headerName] = value
                }
            }
        }
        return result
    }

    /// Replaces `{setting:k}` and `{storage:k}` placeholders; returns `nil` if any placeholder is unset/empty.
    static func interpolate(_ template: String, settings: [String: String], storage: [String: String]) -> String? {
        let pattern = /\{(setting|storage):([A-Za-z0-9_.\-]+)\}/
        var output = ""
        var cursor = template.startIndex
        for match in template.matches(of: pattern) {
            output += template[cursor..<match.range.lowerBound]
            let source = String(match.output.1)
            let key = String(match.output.2)
            let val = (source == "setting" ? settings[key] : storage[key]) ?? ""
            guard !val.isEmpty else { return nil }
            output += val
            cursor = match.range.upperBound
        }
        output += template[cursor...]
        return output.isEmpty ? nil : output
    }

    private static func wildcardMatch(_ text: String, pattern: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: "[^/]*")
        guard let regex = try? NSRegularExpression(pattern: "^\(escaped)$") else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }
}
