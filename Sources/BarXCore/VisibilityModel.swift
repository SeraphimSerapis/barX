import Darwin
import Foundation

public enum VisibilityTier: String, Codable, Sendable, CaseIterable {
    case visible
    case hidden
    case alwaysHidden = "always-hidden"
}

public enum RevealMode: String, Codable, Sendable, CaseIterable {
    case floatingBar = "floating-bar"
    case inlineExpand = "inline-expand"
}

public enum HidingBackend: String, Codable, Sendable, Equatable {
    case assessmentMode = "assessment-mode"
    case controlCenter = "control-center"
    case unavailable
}

public enum StatusIconStyle: String, Codable, Sendable, CaseIterable {
    case ellipsis
    case chevron
    case dots
    case slider
}

public enum SystemItemID: Int, Codable, Sendable, CaseIterable {
    case clock = 2
    case sound = 5
    case wifi = 6
    case controlCenter = 8

    public static let allIDs: [Int] = Array(0..<256)

    public static func allowedIDs(excluding: Set<Int>) -> [Int] {
        allIDs.filter { !excluding.contains($0) }
    }
}

public struct HotKeySpec: Codable, Equatable, Sendable {
    /// Carbon `cmdKey` modifier mask.
    public static let commandModifier: UInt32 = 1 << 8
    /// Carbon `optionKey` modifier mask.
    public static let optionModifier: UInt32 = 1 << 11

    /// Default toggle hotkey: Option+Cmd+B (`kVK_ANSI_B` = 11).
    public static let defaultToggle = HotKeySpec(
        keyCode: 11,
        modifiers: optionModifier | commandModifier,
        displayString: "⌥⌘B"
    )

    /// Default search hotkey: Option+Cmd+K (`kVK_ANSI_K` = 40).
    public static let defaultSearch = HotKeySpec(
        keyCode: 40,
        modifiers: optionModifier | commandModifier,
        displayString: "⌥⌘K"
    )

    public var keyCode: UInt32
    public var modifiers: UInt32
    public var displayString: String

    public init(keyCode: UInt32, modifiers: UInt32, displayString: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.displayString = displayString
    }
}

public struct BarXConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var appRules: [String: VisibilityTier]
    public var defaultVisibility: VisibilityTier
    public var hiddenSystemItems: Set<Int>
    public var revealMode: RevealMode
    public var autoRehideSeconds: Double
    public var hoverToReveal: Bool
    public var clockZoneFixEnabled: Bool
    public var clockZoneWidth: Double
    public var hideProtectionIndicator: Bool
    public var ipcEnabled: Bool
    public var iconStyle: StatusIconStyle
    public var toggleHotKey: HotKeySpec
    public var searchHotKey: HotKeySpec

    public init(
        schemaVersion: Int = 2,
        appRules: [String: VisibilityTier] = [:],
        defaultVisibility: VisibilityTier = .visible,
        hiddenSystemItems: Set<Int> = [],
        revealMode: RevealMode = .floatingBar,
        autoRehideSeconds: Double = 5.0,
        hoverToReveal: Bool = false,
        clockZoneFixEnabled: Bool = true,
        clockZoneWidth: Double = 220,
        hideProtectionIndicator: Bool = false,
        ipcEnabled: Bool = true,
        iconStyle: StatusIconStyle = .ellipsis,
        toggleHotKey: HotKeySpec = .defaultToggle,
        searchHotKey: HotKeySpec = .defaultSearch
    ) {
        self.schemaVersion = schemaVersion
        self.appRules = appRules
        self.defaultVisibility = defaultVisibility
        self.hiddenSystemItems = hiddenSystemItems
        self.revealMode = revealMode
        self.autoRehideSeconds = autoRehideSeconds
        self.hoverToReveal = hoverToReveal
        self.clockZoneFixEnabled = clockZoneFixEnabled
        self.clockZoneWidth = clockZoneWidth
        self.hideProtectionIndicator = hideProtectionIndicator
        self.ipcEnabled = ipcEnabled
        self.iconStyle = iconStyle
        self.toggleHotKey = toggleHotKey
        self.searchHotKey = searchHotKey
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case appRules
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
        case toggleHotKey
        case searchHotKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BarXConfig()
        let decodedVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? defaults.schemaVersion
        self.schemaVersion = max(decodedVersion, Self.currentSchemaVersion)
        if let rules = try? container.decodeIfPresent([String: VisibilityTier].self, forKey: .appRules) {
            self.appRules = rules
        } else if let rawRules = try? container.decodeIfPresent([String: String].self, forKey: .appRules) {
            var filtered: [String: VisibilityTier] = [:]
            for (bundleID, rawTier) in rawRules {
                if let tier = VisibilityTier(rawValue: rawTier) {
                    filtered[bundleID] = tier
                }
            }
            self.appRules = filtered
        } else {
            self.appRules = defaults.appRules
        }
        self.defaultVisibility = (try? container.decodeIfPresent(VisibilityTier.self, forKey: .defaultVisibility)) ?? defaults.defaultVisibility
        self.hiddenSystemItems = (try? container.decodeIfPresent(Set<Int>.self, forKey: .hiddenSystemItems)) ?? defaults.hiddenSystemItems
        self.revealMode = (try? container.decodeIfPresent(RevealMode.self, forKey: .revealMode)) ?? defaults.revealMode
        self.autoRehideSeconds = (try? container.decodeIfPresent(Double.self, forKey: .autoRehideSeconds)) ?? defaults.autoRehideSeconds
        self.hoverToReveal = (try? container.decodeIfPresent(Bool.self, forKey: .hoverToReveal)) ?? defaults.hoverToReveal
        self.clockZoneFixEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .clockZoneFixEnabled)) ?? defaults.clockZoneFixEnabled
        self.clockZoneWidth = (try? container.decodeIfPresent(Double.self, forKey: .clockZoneWidth)) ?? defaults.clockZoneWidth
        self.hideProtectionIndicator = (try? container.decodeIfPresent(Bool.self, forKey: .hideProtectionIndicator)) ?? defaults.hideProtectionIndicator
        self.ipcEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .ipcEnabled)) ?? defaults.ipcEnabled
        self.iconStyle = (try? container.decodeIfPresent(StatusIconStyle.self, forKey: .iconStyle)) ?? defaults.iconStyle
        self.toggleHotKey = (try? container.decodeIfPresent(HotKeySpec.self, forKey: .toggleHotKey)) ?? defaults.toggleHotKey
        self.searchHotKey = (try? container.decodeIfPresent(HotKeySpec.self, forKey: .searchHotKey)) ?? defaults.searchHotKey
    }
}

public final class BarXConfigStore: Sendable {
    public static var defaultURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("BarX", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }

    public let url: URL

    public init(url: URL = BarXConfigStore.defaultURL) {
        self.url = url
    }

    public func load() -> BarXConfig {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return BarXConfig()
        }
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(BarXConfig.self, from: data)
        } catch {
            let backupURL = url.deletingLastPathComponent()
                .appendingPathComponent("\(url.lastPathComponent).corrupt-\(Int(Date().timeIntervalSince1970))")
            try? data.write(to: backupURL, options: .atomic)
            _ = chmod(backupURL.path, 0o600)
            return BarXConfig()
        }
    }

    public func save(_ config: BarXConfig) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        _ = chmod(directory.path, 0o700)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
        _ = chmod(url.path, 0o600)
    }
}

/// Persists the exact set of bundle IDs that BarX itself switched to `isAllowed = false`
/// in Control Center's `trackedApplications`, so expand/quit/crash-recovery never touch
/// apps the user manually disabled in System Settings.
public struct ManagedHiddenLedgerStore: Sendable {
    public enum LoadResult: Sendable, Equatable {
        case missing
        case loaded(Set<String>)
        case corrupt(String)
    }

    public static var defaultURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("BarX", isDirectory: true)
            .appendingPathComponent("managed-hidden.json", isDirectory: false)
    }

    public let url: URL

    public init(url: URL = ManagedHiddenLedgerStore.defaultURL) {
        self.url = url
    }

    public func loadChecked() -> LoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .corrupt(error.localizedDescription)
        }
        do {
            let ids = try JSONDecoder().decode([String].self, from: data)
            return .loaded(Set(ids))
        } catch {
            return .corrupt(error.localizedDescription)
        }
    }

    public func load() -> Set<String> {
        switch loadChecked() {
        case let .loaded(ids):
            return ids
        case .missing, .corrupt:
            return []
        }
    }

    public func save(_ bundleIDs: Set<String>) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        _ = chmod(directory.path, 0o700)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(bundleIDs.sorted())
        try data.write(to: url, options: .atomic)
        _ = chmod(url.path, 0o600)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}
