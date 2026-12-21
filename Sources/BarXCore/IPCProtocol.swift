import Foundation

public enum IndicatorAction: String, Codable, Sendable, CaseIterable {
    case status
    case hide
    case restore
}

public enum IPCCommand: Codable, Sendable, Equatable {
    case ping
    case status
    case list(tier: VisibilityTier?, runningOnly: Bool)
    case setVisibility(targets: [String], tier: VisibilityTier)
    case reveal(target: String)
    case expand(includeAlwaysHidden: Bool)
    case collapse
    case toggle(includeAlwaysHidden: Bool)
    case getConfig
    case setConfig(key: String, value: String)
    case indicator(action: IndicatorAction)
    case schema

    private enum CodingKeys: String, CodingKey {
        case op
        case tier
        case runningOnly
        case targets
        case target
        case includeAlwaysHidden
        case key
        case value
        case action
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let op = try container.decode(String.self, forKey: .op)
        switch op {
        case "ping":
            self = .ping
        case "status":
            self = .status
        case "list":
            let tier = try container.decodeIfPresent(VisibilityTier.self, forKey: .tier)
            let runningOnly = try container.decodeIfPresent(Bool.self, forKey: .runningOnly) ?? false
            self = .list(tier: tier, runningOnly: runningOnly)
        case "setVisibility":
            let targets = try container.decode([String].self, forKey: .targets)
            let tier = try container.decode(VisibilityTier.self, forKey: .tier)
            self = .setVisibility(targets: targets, tier: tier)
        case "reveal":
            let target = try container.decode(String.self, forKey: .target)
            self = .reveal(target: target)
        case "expand":
            let includeAll = try container.decodeIfPresent(Bool.self, forKey: .includeAlwaysHidden) ?? false
            self = .expand(includeAlwaysHidden: includeAll)
        case "collapse":
            self = .collapse
        case "toggle":
            let includeAll = try container.decodeIfPresent(Bool.self, forKey: .includeAlwaysHidden) ?? false
            self = .toggle(includeAlwaysHidden: includeAll)
        case "getConfig":
            self = .getConfig
        case "setConfig":
            let key = try container.decode(String.self, forKey: .key)
            let value = try container.decode(String.self, forKey: .value)
            self = .setConfig(key: key, value: value)
        case "indicator":
            let action = try container.decode(IndicatorAction.self, forKey: .action)
            self = .indicator(action: action)
        case "schema":
            self = .schema
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .op,
                in: container,
                debugDescription: "Unknown IPC command op: \(op)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ping:
            try container.encode("ping", forKey: .op)
        case .status:
            try container.encode("status", forKey: .op)
        case let .list(tier, runningOnly):
            try container.encode("list", forKey: .op)
            try container.encodeIfPresent(tier, forKey: .tier)
            try container.encode(runningOnly, forKey: .runningOnly)
        case let .setVisibility(targets, tier):
            try container.encode("setVisibility", forKey: .op)
            try container.encode(targets, forKey: .targets)
            try container.encode(tier, forKey: .tier)
        case let .reveal(target):
            try container.encode("reveal", forKey: .op)
            try container.encode(target, forKey: .target)
        case let .expand(includeAlwaysHidden):
            try container.encode("expand", forKey: .op)
            try container.encode(includeAlwaysHidden, forKey: .includeAlwaysHidden)
        case .collapse:
            try container.encode("collapse", forKey: .op)
        case let .toggle(includeAlwaysHidden):
            try container.encode("toggle", forKey: .op)
            try container.encode(includeAlwaysHidden, forKey: .includeAlwaysHidden)
        case .getConfig:
            try container.encode("getConfig", forKey: .op)
        case let .setConfig(key, value):
            try container.encode("setConfig", forKey: .op)
            try container.encode(key, forKey: .key)
            try container.encode(value, forKey: .value)
        case let .indicator(action):
            try container.encode("indicator", forKey: .op)
            try container.encode(action, forKey: .action)
        case .schema:
            try container.encode("schema", forKey: .op)
        }
    }
}

public struct IPCRequest: Codable, Sendable, Equatable {
    public var id: String?
    public var command: IPCCommand

    public init(id: String? = nil, command: IPCCommand) {
        self.id = id
        self.command = command
    }
}

public struct IPCStatusPayload: Codable, Sendable, Equatable {
    public var version: String
    public var isExpanded: Bool
    public var includeAlwaysHidden: Bool
    public var allowListAvailable: Bool
    public var assertionActive: Bool
    public var clockZoneActive: Bool
    public var hideProtectionIndicator: Bool
    public var visibleCount: Int
    public var hiddenCount: Int
    public var alwaysHiddenCount: Int
    public var socketPath: String
    public var isTrusted: Bool
    public var hidingBackend: HidingBackend
    public var needsMenuBarAccess: Bool

    public init(
        version: String,
        isExpanded: Bool,
        includeAlwaysHidden: Bool,
        allowListAvailable: Bool,
        assertionActive: Bool,
        clockZoneActive: Bool,
        hideProtectionIndicator: Bool,
        visibleCount: Int,
        hiddenCount: Int,
        alwaysHiddenCount: Int,
        socketPath: String,
        isTrusted: Bool = true,
        hidingBackend: HidingBackend = .assessmentMode,
        needsMenuBarAccess: Bool = false
    ) {
        self.version = version
        self.isExpanded = isExpanded
        self.includeAlwaysHidden = includeAlwaysHidden
        self.allowListAvailable = allowListAvailable
        self.assertionActive = assertionActive
        self.clockZoneActive = clockZoneActive
        self.hideProtectionIndicator = hideProtectionIndicator
        self.visibleCount = visibleCount
        self.hiddenCount = hiddenCount
        self.alwaysHiddenCount = alwaysHiddenCount
        self.socketPath = socketPath
        self.isTrusted = isTrusted
        self.hidingBackend = hidingBackend
        self.needsMenuBarAccess = needsMenuBarAccess
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case isExpanded
        case includeAlwaysHidden
        case allowListAvailable
        case assertionActive
        case clockZoneActive
        case hideProtectionIndicator
        case visibleCount
        case hiddenCount
        case alwaysHiddenCount
        case socketPath
        case isTrusted
        case hidingBackend
        case needsMenuBarAccess
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(String.self, forKey: .version)
        self.isExpanded = try container.decode(Bool.self, forKey: .isExpanded)
        self.includeAlwaysHidden = try container.decode(Bool.self, forKey: .includeAlwaysHidden)
        self.allowListAvailable = try container.decode(Bool.self, forKey: .allowListAvailable)
        self.assertionActive = try container.decode(Bool.self, forKey: .assertionActive)
        self.clockZoneActive = try container.decode(Bool.self, forKey: .clockZoneActive)
        self.hideProtectionIndicator = try container.decode(Bool.self, forKey: .hideProtectionIndicator)
        self.visibleCount = try container.decode(Int.self, forKey: .visibleCount)
        self.hiddenCount = try container.decode(Int.self, forKey: .hiddenCount)
        self.alwaysHiddenCount = try container.decode(Int.self, forKey: .alwaysHiddenCount)
        self.socketPath = try container.decode(String.self, forKey: .socketPath)
        self.isTrusted = (try? container.decodeIfPresent(Bool.self, forKey: .isTrusted)) ?? true
        if let backend = try? container.decodeIfPresent(HidingBackend.self, forKey: .hidingBackend) {
            self.hidingBackend = backend
        } else {
            self.hidingBackend = .assessmentMode
        }
        self.needsMenuBarAccess = (try? container.decodeIfPresent(Bool.self, forKey: .needsMenuBarAccess)) ?? false
    }
}

public struct IPCItemPayload: Codable, Sendable, Equatable {
    public var bundleID: String
    public var displayName: String
    public var tier: VisibilityTier
    public var isRunning: Bool
    public var isApple: Bool
    public var isSystemItem: Bool
    public var systemItemID: Int?
    public var disallowedBySystemSettings: Bool
    public var isOffScreenOrNotched: Bool

    public init(
        bundleID: String,
        displayName: String,
        tier: VisibilityTier,
        isRunning: Bool,
        isApple: Bool,
        isSystemItem: Bool = false,
        systemItemID: Int? = nil,
        disallowedBySystemSettings: Bool = false,
        isOffScreenOrNotched: Bool = false
    ) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.tier = tier
        self.isRunning = isRunning
        self.isApple = isApple
        self.isSystemItem = isSystemItem
        self.systemItemID = systemItemID
        self.disallowedBySystemSettings = disallowedBySystemSettings
        self.isOffScreenOrNotched = isOffScreenOrNotched
    }
}

public struct IPCIndicatorPayload: Codable, Sendable, Equatable {
    public var available: Bool
    public var hideEnabled: Bool
    public var activeClients: [ProtectionClientInfo]
    public var message: String?
    public var liveActivityHidden: Bool?
    public var fallbackIconLockedByOS: Bool?

    public init(
        available: Bool,
        hideEnabled: Bool,
        activeClients: [ProtectionClientInfo] = [],
        message: String? = nil,
        liveActivityHidden: Bool? = nil,
        fallbackIconLockedByOS: Bool? = nil
    ) {
        self.available = available
        self.hideEnabled = hideEnabled
        self.activeClients = activeClients
        self.message = message
        self.liveActivityHidden = liveActivityHidden
        self.fallbackIconLockedByOS = fallbackIconLockedByOS
    }
}

public struct IPCCommandSchema: Codable, Sendable, Equatable {
    public var op: String
    public var cli: String
    public var description: String
    public var params: [String]

    public init(op: String, cli: String, description: String, params: [String]) {
        self.op = op
        self.cli = cli
        self.description = description
        self.params = params
    }
}

public struct IPCConfigKeySchema: Codable, Sendable, Equatable {
    public var key: String
    public var type: String
    public var defaultValue: String
    public var description: String

    public init(key: String, type: String, defaultValue: String, description: String) {
        self.key = key
        self.type = type
        self.defaultValue = defaultValue
        self.description = description
    }
}

public struct IPCSchemaPayload: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var socketEnvVar: String
    public var defaultSocketPath: String
    public var commands: [IPCCommandSchema]
    public var configKeys: [IPCConfigKeySchema]
    public var exitCodes: [String: String]

    public init(
        schemaVersion: Int,
        socketEnvVar: String,
        defaultSocketPath: String,
        commands: [IPCCommandSchema],
        configKeys: [IPCConfigKeySchema],
        exitCodes: [String: String]
    ) {
        self.schemaVersion = schemaVersion
        self.socketEnvVar = socketEnvVar
        self.defaultSocketPath = defaultSocketPath
        self.commands = commands
        self.configKeys = configKeys
        self.exitCodes = exitCodes
    }
}

public struct IPCError: Codable, Sendable, Equatable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public enum IPCResult: Codable, Sendable, Equatable {
    case pong(version: String)
    case status(IPCStatusPayload)
    case items([IPCItemPayload])
    case updated(targets: [String], tier: VisibilityTier)
    case revealed(target: String)
    case state(isExpanded: Bool, includeAlwaysHidden: Bool)
    case config(BarXConfig)
    case indicator(IPCIndicatorPayload)
    case schema(IPCSchemaPayload)

    private enum CodingKeys: String, CodingKey {
        case type
        case version
        case status
        case items
        case targets
        case tier
        case target
        case isExpanded
        case includeAlwaysHidden
        case config
        case indicator
        case schema
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "pong":
            self = .pong(version: try container.decode(String.self, forKey: .version))
        case "status":
            self = .status(try container.decode(IPCStatusPayload.self, forKey: .status))
        case "items":
            self = .items(try container.decode([IPCItemPayload].self, forKey: .items))
        case "updated":
            self = .updated(
                targets: try container.decode([String].self, forKey: .targets),
                tier: try container.decode(VisibilityTier.self, forKey: .tier)
            )
        case "revealed":
            self = .revealed(target: try container.decode(String.self, forKey: .target))
        case "state":
            self = .state(
                isExpanded: try container.decode(Bool.self, forKey: .isExpanded),
                includeAlwaysHidden: try container.decode(Bool.self, forKey: .includeAlwaysHidden)
            )
        case "config":
            self = .config(try container.decode(BarXConfig.self, forKey: .config))
        case "indicator":
            self = .indicator(try container.decode(IPCIndicatorPayload.self, forKey: .indicator))
        case "schema":
            self = .schema(try container.decode(IPCSchemaPayload.self, forKey: .schema))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown IPC result type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .pong(version):
            try container.encode("pong", forKey: .type)
            try container.encode(version, forKey: .version)
        case let .status(payload):
            try container.encode("status", forKey: .type)
            try container.encode(payload, forKey: .status)
        case let .items(items):
            try container.encode("items", forKey: .type)
            try container.encode(items, forKey: .items)
        case let .updated(targets, tier):
            try container.encode("updated", forKey: .type)
            try container.encode(targets, forKey: .targets)
            try container.encode(tier, forKey: .tier)
        case let .revealed(target):
            try container.encode("revealed", forKey: .type)
            try container.encode(target, forKey: .target)
        case let .state(isExpanded, includeAlwaysHidden):
            try container.encode("state", forKey: .type)
            try container.encode(isExpanded, forKey: .isExpanded)
            try container.encode(includeAlwaysHidden, forKey: .includeAlwaysHidden)
        case let .config(config):
            try container.encode("config", forKey: .type)
            try container.encode(config, forKey: .config)
        case let .indicator(payload):
            try container.encode("indicator", forKey: .type)
            try container.encode(payload, forKey: .indicator)
        case let .schema(payload):
            try container.encode("schema", forKey: .type)
            try container.encode(payload, forKey: .schema)
        }
    }
}

public struct IPCResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var id: String?
    public var schemaVersion: Int
    public var result: IPCResult?
    public var error: IPCError?

    public init(
        ok: Bool,
        id: String? = nil,
        schemaVersion: Int = IPCProtocol.ipcSchemaVersion,
        result: IPCResult? = nil,
        error: IPCError? = nil
    ) {
        self.ok = ok
        self.id = id
        self.schemaVersion = schemaVersion
        self.result = result
        self.error = error
    }

    public static func success(id: String? = nil, result: IPCResult) -> IPCResponse {
        IPCResponse(ok: true, id: id, schemaVersion: IPCProtocol.ipcSchemaVersion, result: result, error: nil)
    }

    public static func failure(id: String? = nil, code: String, message: String) -> IPCResponse {
        IPCResponse(ok: false, id: id, schemaVersion: IPCProtocol.ipcSchemaVersion, result: nil, error: IPCError(code: code, message: message))
    }
}

public enum BarXVersion {
    public static let current = "0.2.0"

    public static func displayString(version: String, commit: String?, buildDate: String?) -> String {
        let base = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBase = base.isEmpty ? current : base
        let cleanCommit = commit?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDate = buildDate?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = [cleanCommit, cleanDate].compactMap { value -> String? in
            guard let value, !value.isEmpty else { return nil }
            return value
        }
        guard !parts.isEmpty else {
            return resolvedBase
        }
        return "\(resolvedBase) (\(parts.joined(separator: ", ")))"
    }

    public static func bundleDisplayVersion(infoDictionary: [String: Any]?) -> String {
        let shortVersion = infoDictionary?["CFBundleShortVersionString"] as? String ?? current
        let commit = infoDictionary?["BarXGitCommit"] as? String
        let buildDate = infoDictionary?["BarXBuildDate"] as? String
        return displayString(version: shortVersion, commit: commit, buildDate: buildDate)
    }
}

public enum BarXConfigKey: String, CaseIterable, Sendable {
    case defaultVisibility
    case hiddenSystemItems
    case revealMode
    case autoRehideSeconds
    case hoverToReveal
    case clockZoneFixEnabled
    case clockZoneWidth
    case hideProtectionIndicator
    case ipcEnabled
    case iconStyle

    public var schema: IPCConfigKeySchema {
        switch self {
        case .defaultVisibility:
            return IPCConfigKeySchema(key: rawValue, type: "visible|hidden|always-hidden", defaultValue: "visible", description: "Default tier for apps without an explicit rule.")
        case .hiddenSystemItems:
            return IPCConfigKeySchema(key: rawValue, type: "comma-separated ints", defaultValue: "", description: "System item IDs hidden while collapsed (e.g. 2=clock,5=sound,6=wifi,8=controlCenter).")
        case .revealMode:
            return IPCConfigKeySchema(key: rawValue, type: "floating-bar|inline-expand", defaultValue: "floating-bar", description: "How hidden items are revealed.")
        case .autoRehideSeconds:
            return IPCConfigKeySchema(key: rawValue, type: "double", defaultValue: "5.0", description: "Seconds before auto-collapsing after reveal (0 disables).")
        case .hoverToReveal:
            return IPCConfigKeySchema(key: rawValue, type: "bool", defaultValue: "false", description: "Expand when hovering over the BarX icon.")
        case .clockZoneFixEnabled:
            return IPCConfigKeySchema(key: rawValue, type: "bool", defaultValue: "true", description: "Temporarily lift allow-list assertion when pointer enters the clock zone.")
        case .clockZoneWidth:
            return IPCConfigKeySchema(key: rawValue, type: "double", defaultValue: "220", description: "Width in points from the right edge treated as the clock zone.")
        case .hideProtectionIndicator:
            return IPCConfigKeySchema(key: rawValue, type: "bool", defaultValue: "false", description: "Hide the macOS Accessibility Protection Override indicator.")
        case .ipcEnabled:
            return IPCConfigKeySchema(key: rawValue, type: "bool", defaultValue: "true", description: "Enable the local Unix-domain IPC socket server.")
        case .iconStyle:
            return IPCConfigKeySchema(key: rawValue, type: "ellipsis|chevron|dots|slider", defaultValue: "ellipsis", description: "Status bar icon style for BarX.")
        }
    }
}

public enum IPCProtocol {
    public static let ipcSchemaVersion = 1
    public static let socketEnvVar = "BARX_SOCKET"

    public static func makeSchema(defaultSocketPath: String = IPCTransport.defaultSocketPath) -> IPCSchemaPayload {
        IPCSchemaPayload(
            schemaVersion: ipcSchemaVersion,
            socketEnvVar: socketEnvVar,
            defaultSocketPath: defaultSocketPath,
            commands: [
                IPCCommandSchema(op: "ping", cli: "(internal)", description: "Check if BarX is alive and report its version.", params: []),
                IPCCommandSchema(op: "status", cli: "barx status", description: "Report current expansion, assertion, indicator, and item counts.", params: []),
                IPCCommandSchema(op: "list", cli: "barx list [--tier visible|hidden|always-hidden] [--running-only]", description: "List menu bar items and their effective visibility tier.", params: ["tier?: visible|hidden|always-hidden", "runningOnly?: bool"]),
                IPCCommandSchema(op: "setVisibility", cli: "barx show|hide|always-hide <target...> | barx set <tier> <target...>", description: "Assign visibility tier to one or more bundle IDs or app names.", params: ["targets: string[]", "tier: visible|hidden|always-hidden"]),
                IPCCommandSchema(op: "reveal", cli: "barx reveal <target>", description: "Temporarily reveal and activate a single menu bar item.", params: ["target: string"]),
                IPCCommandSchema(op: "expand", cli: "barx expand [--all]", description: "Expand hidden menu bar items (optionally including always-hidden items).", params: ["includeAlwaysHidden?: bool"]),
                IPCCommandSchema(op: "collapse", cli: "barx collapse", description: "Collapse the menu bar back to visible items only.", params: []),
                IPCCommandSchema(op: "toggle", cli: "barx toggle [--all]", description: "Toggle expanded/collapsed state.", params: ["includeAlwaysHidden?: bool"]),
                IPCCommandSchema(op: "getConfig", cli: "barx config get", description: "Return the active BarXConfig JSON.", params: []),
                IPCCommandSchema(op: "setConfig", cli: "barx config set <key> <value>", description: "Update a single configuration key and persist it.", params: ["key: string", "value: string"]),
                IPCCommandSchema(op: "indicator", cli: "barx indicator <status|hide|restore>", description: "Inspect, hide, or restore the macOS Protection Override Live Activity indicator.", params: ["action: status|hide|restore"]),
                IPCCommandSchema(op: "schema", cli: "barx schema", description: "Return this machine-readable schema (works offline).", params: []),
            ],
            configKeys: BarXConfigKey.allCases.map(\.schema),
            exitCodes: [
                "0": "Success",
                "1": "Usage error or invalid arguments",
                "2": "BarX.app not running or IPC socket unreachable",
                "3": "Server returned an error response",
            ]
        )
    }
}
