import Darwin
import Foundation

/// Wire-compatible encoded plist value matching `scripts/hide-ax-indicator.sh` (`backup.json` v1).
public struct EncodedPlistValue: Codable, Sendable, Equatable {
    public var type: String
    public var data: String?

    public init(type: String, data: String? = nil) {
        self.type = type
        self.data = data
    }

    public static func encodeBool(_ value: Bool) -> EncodedPlistValue? {
        guard let blob = try? PropertyListSerialization.data(
            fromPropertyList: value,
            format: .binary,
            options: 0
        ) else {
            return nil
        }
        return EncodedPlistValue(type: "bplist_b64", data: blob.base64EncodedString())
    }

    public func decodeBool() -> Bool? {
        guard type == "bplist_b64",
              let data,
              let raw = Data(base64Encoded: data),
              let decoded = try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil),
              let flag = decoded as? Bool
        else {
            return nil
        }
        return flag
    }
}

/// Shared v1 backup format stored at `~/.config/hide-ax-indicator/backup.json` so both
/// `BarX.app` and `scripts/hide-ax-indicator.sh` can restore each other's changes.
public struct IndicatorBackup: Codable, Sendable, Equatable {
    public struct UniversalAccessSection: Codable, Sendable, Equatable {
        public var had_hidden_clients: Bool
        public var hidden_clients: [String]?
        public var added_clients: [String]?

        public init(
            had_hidden_clients: Bool,
            hidden_clients: [String]? = nil,
            added_clients: [String]? = nil
        ) {
            self.had_hidden_clients = had_hidden_clients
            self.hidden_clients = hidden_clients
            self.added_clients = added_clients
        }
    }

    public struct AXVisualHostSection: Codable, Sendable, Equatable {
        public var managed: Bool?
        public var had_visible_cc: Bool
        public var visible_cc: EncodedPlistValue?

        public init(
            managed: Bool? = nil,
            had_visible_cc: Bool,
            visible_cc: EncodedPlistValue? = nil
        ) {
            self.managed = managed
            self.had_visible_cc = had_visible_cc
            self.visible_cc = visible_cc
        }
    }

    public struct ControlCenterSection: Codable, Sendable, Equatable {
        public var managed: Bool?
        public var had_tracked_applications: Bool?
        public var had_entry: Bool
        public var entry_index: Int?
        public var entry_is_allowed: Bool?
        public var entry_key: EncodedPlistValue?
        public var entry_value: EncodedPlistValue?

        public init(
            managed: Bool? = nil,
            had_tracked_applications: Bool? = nil,
            had_entry: Bool,
            entry_index: Int? = nil,
            entry_is_allowed: Bool? = nil,
            entry_key: EncodedPlistValue? = nil,
            entry_value: EncodedPlistValue? = nil
        ) {
            self.managed = managed
            self.had_tracked_applications = had_tracked_applications
            self.had_entry = had_entry
            self.entry_index = entry_index
            self.entry_is_allowed = entry_is_allowed
            self.entry_key = entry_key
            self.entry_value = entry_value
        }
    }

    public var version: Int
    public var mode: String
    public var universalaccess: UniversalAccessSection
    public var axvisual_currenthost: AXVisualHostSection
    public var axvisual_anyhost: AXVisualHostSection
    public var controlcenter: ControlCenterSection

    public init(
        version: Int = 1,
        mode: String = "live",
        universalaccess: UniversalAccessSection,
        axvisual_currenthost: AXVisualHostSection,
        axvisual_anyhost: AXVisualHostSection,
        controlcenter: ControlCenterSection
    ) {
        self.version = version
        self.mode = mode
        self.universalaccess = universalaccess
        self.axvisual_currenthost = axvisual_currenthost
        self.axvisual_anyhost = axvisual_anyhost
        self.controlcenter = controlcenter
    }

    public var isAXVisualCurrentHostManaged: Bool {
        axvisual_currenthost.managed ?? true
    }

    public var isAXVisualAnyHostManaged: Bool {
        axvisual_anyhost.managed ?? true
    }

    public var isControlCenterManaged: Bool {
        controlcenter.managed ?? true
    }

    /// Computes restored `APIUsageLiveActivityHiddenClients` values while preserving clients
    /// added externally after hide (matching `scripts/hide-ax-indicator.sh`).
    public static func computeRestoredClients(
        currentPersisted: [String],
        section: UniversalAccessSection
    ) -> (targetIDs: [String], unhideIDs: [String], shouldDeleteKeyWhenEmpty: Bool) {
        let currentNorm = dedupePreservingOrder(currentPersisted)
        let restoreIDs = section.had_hidden_clients
            ? dedupePreservingOrder(section.hidden_clients ?? [])
            : []

        if let addedRaw = section.added_clients {
            let addedSet = Set(addedRaw.map(ControlCenterAllowlist.normalizeIdentityKey))
            var targetIDs = currentNorm.filter { !addedSet.contains($0) }
            for id in restoreIDs where !targetIDs.contains(id) {
                targetIDs.append(id)
            }
            let targetSet = Set(targetIDs)
            let unhideIDs = currentNorm.filter { addedSet.contains($0) && !targetSet.contains($0) }
            return (targetIDs, unhideIDs, !section.had_hidden_clients)
        } else {
            let targetSet = Set(restoreIDs)
            let unhideIDs = currentNorm.filter { !targetSet.contains($0) }
            return (restoreIDs, unhideIDs, !section.had_hidden_clients)
        }
    }

    public static func dedupePreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let norm = ControlCenterAllowlist.normalizeIdentityKey(raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !norm.isEmpty, seen.insert(norm).inserted else { continue }
            out.append(norm)
        }
        return out
    }
}

/// Legacy `UserDefaults` backup format written by older `BarX.app` builds, migrated once on read.
public struct LegacyAppIndicatorBackupRecord: Codable, Sendable, Equatable {
    public var liveActivityHiddenByClient: [String: Bool]
    public var axVisualHadEntry: Bool?
    public var axVisualIsAllowed: Bool?
    public var axVisualCurrentHostHadVisibleCC: Bool?
    public var axVisualCurrentHostVisibleCC: Bool?
    public var axVisualAnyHostHadVisibleCC: Bool?
    public var axVisualAnyHostVisibleCC: Bool?
    public var savedAt: Date

    public init(
        liveActivityHiddenByClient: [String: Bool],
        axVisualHadEntry: Bool? = nil,
        axVisualIsAllowed: Bool? = nil,
        axVisualCurrentHostHadVisibleCC: Bool? = nil,
        axVisualCurrentHostVisibleCC: Bool? = nil,
        axVisualAnyHostHadVisibleCC: Bool? = nil,
        axVisualAnyHostVisibleCC: Bool? = nil,
        savedAt: Date = Date()
    ) {
        self.liveActivityHiddenByClient = liveActivityHiddenByClient
        self.axVisualHadEntry = axVisualHadEntry
        self.axVisualIsAllowed = axVisualIsAllowed
        self.axVisualCurrentHostHadVisibleCC = axVisualCurrentHostHadVisibleCC
        self.axVisualCurrentHostVisibleCC = axVisualCurrentHostVisibleCC
        self.axVisualAnyHostHadVisibleCC = axVisualAnyHostHadVisibleCC
        self.axVisualAnyHostVisibleCC = axVisualAnyHostVisibleCC
        self.savedAt = savedAt
    }

    public func toSharedBackup() -> IndicatorBackup {
        let sorted = liveActivityHiddenByClient.sorted { $0.key < $1.key }
        let originalHidden = sorted.compactMap { $0.value ? ControlCenterAllowlist.normalizeIdentityKey($0.key) : nil }
        let added = sorted.compactMap { !$0.value ? ControlCenterAllowlist.normalizeIdentityKey($0.key) : nil }

        let curManaged = axVisualCurrentHostHadVisibleCC != nil
        let curHad = axVisualCurrentHostHadVisibleCC ?? false
        let curVal = (curHad ? axVisualCurrentHostVisibleCC : nil).flatMap(EncodedPlistValue.encodeBool)

        let anyManaged = axVisualAnyHostHadVisibleCC != nil
        let anyHad = axVisualAnyHostHadVisibleCC ?? false
        let anyVal = (anyHad ? axVisualAnyHostVisibleCC : nil).flatMap(EncodedPlistValue.encodeBool)

        let ccManaged = axVisualHadEntry != nil
        let ccHad = axVisualHadEntry ?? false

        return IndicatorBackup(
            version: 1,
            mode: "live",
            universalaccess: .init(
                had_hidden_clients: !originalHidden.isEmpty,
                hidden_clients: originalHidden.isEmpty ? nil : originalHidden,
                added_clients: added
            ),
            axvisual_currenthost: .init(
                managed: curManaged,
                had_visible_cc: curHad,
                visible_cc: curVal
            ),
            axvisual_anyhost: .init(
                managed: anyManaged,
                had_visible_cc: anyHad,
                visible_cc: anyVal
            ),
            controlcenter: .init(
                managed: ccManaged,
                had_tracked_applications: ccManaged ? true : nil,
                had_entry: ccHad,
                entry_index: nil,
                entry_is_allowed: ccHad ? axVisualIsAllowed : nil,
                entry_key: nil,
                entry_value: nil
            )
        )
    }
}

public struct IndicatorBackupStore: Sendable {
    public let fileURL: URL

    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/hide-ax-indicator/backup.json")
    }

    public init(fileURL: URL = IndicatorBackupStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    public func load() -> IndicatorBackup? {
        guard let data = try? Data(contentsOf: fileURL),
              let backup = try? JSONDecoder().decode(IndicatorBackup.self, from: data),
              backup.version == 1,
              backup.mode == "live" || backup.mode == "fixture"
        else {
            return nil
        }
        return backup
    }

    public func save(_ backup: IndicatorBackup) throws {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        let dirExisted = fm.fileExists(atPath: dir.path)
        if !dirExisted {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = chmod(dir.path, 0o700)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(backup)
        data.append(0x0A)

        let tmpURL = dir.appendingPathComponent(".backup-\(UUID().uuidString).json")
        do {
            try data.write(to: tmpURL, options: .atomic)
            _ = chmod(tmpURL.path, 0o600)
            if fm.fileExists(atPath: fileURL.path) {
                _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: fileURL)
            }
            _ = chmod(fileURL.path, 0o600)
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
