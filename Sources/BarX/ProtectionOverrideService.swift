import AppKit
import BarXCore
import CoreFoundation
import Foundation

struct ProtectionOverrideStatus: Sendable, Equatable {
    var macOSVersion: String
    var apiAvailable: Bool
    var controlCenterReadable: Bool
    var universalAccessReadable: Bool
    var liveActivityHidden: Bool
    var liveActivityHiddenByClient: [String: Bool]
    var axVisualIconAllowed: Bool?
    var activeClients: [ProtectionClientInfo]
    var hasBackup: Bool
    var message: String?

    var toIPCPayload: IPCIndicatorPayload {
        IPCIndicatorPayload(
            available: apiAvailable,
            hideEnabled: liveActivityHidden || axVisualIconAllowed == false,
            activeClients: activeClients,
            message: message
        )
    }
}

enum ProtectionOverrideError: LocalizedError {
    case apiUnavailable
    case controlCenterAccessDenied
    case backupMissing
    case malformedTrackedData
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            return "Protection Override API is not available on this macOS version."
        case .controlCenterAccessDenied:
            return "BarX does not have access to Control Center preferences. Grant scoped access in Settings -> Indicator."
        case .backupMissing:
            return "No saved backup found to restore original indicator settings."
        case .malformedTrackedData:
            return "Control Center trackedApplications plist data has an unexpected format."
        case let .writeFailed(detail):
            return "Could not update indicator preferences: \(detail)"
        }
    }
}

/// Opt-in service for inspecting, hiding, and restoring the macOS 27.3/27.4
/// Protection Override Live Activity pill and AXVisualSupportAgent fallback icon.
/// Uses NSOpenPanel security-scoped bookmarks so Full Disk Access is never required.
@MainActor
final class ProtectionOverrideService {
    enum AccessScope: String {
        case controlCenter
        case universalAccess

        var bookmarkKey: String {
            switch self {
            case .controlCenter: return "protectionOverride.bookmark.controlCenter"
            case .universalAccess: return "protectionOverride.bookmark.universalAccess"
            }
        }

        var targetURL: URL {
            let home = FileManager.default.homeDirectoryForCurrentUser
            switch self {
            case .controlCenter:
                return home.appendingPathComponent(
                    "Library/Group Containers/group.com.apple.controlcenter/Library/Preferences",
                    isDirectory: true
                )
            case .universalAccess:
                return home.appendingPathComponent(
                    "Library/Preferences/com.apple.universalaccess.plist",
                    isDirectory: false
                )
            }
        }

        var panelPrompt: String {
            switch self {
            case .controlCenter:
                return "Allow BarX to access Control Center preferences to manage the AXVisualSupportAgent icon."
            case .universalAccess:
                return "Allow BarX to read com.apple.universalaccess.plist to detect active Protection Override clients."
            }
        }
    }

    private struct BackupRecord: Codable {
        var liveActivityHiddenByClient: [String: Bool]
        var axVisualHadEntry: Bool?
        var axVisualIsAllowed: Bool?
        var savedAt: Date
    }

    static let uaDomain = "com.apple.universalaccess"
    static let uaDisplayKey = "DisplayInUseState"
    static let uaHiddenKey = "APIUsageLiveActivityHiddenClients"
    static let ccTrackedKey = "trackedApplications"
    static let liveActivityNotify = "com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

    private static let backupKey = "protectionOverride.backup"

    static var ccDomainPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter")
            .path
    }

    static var ccPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist")
    }

    static var uaPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.universalaccess.plist")
    }

    var hasBackup: Bool {
        loadBackup() != nil
    }

    var macOSVersionString: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Prompts the user for scoped access to either Control Center's Preferences directory
    /// or `com.apple.universalaccess.plist` using `NSOpenPanel`.
    @discardableResult
    func requestAccess(for scope: AccessScope) -> Bool {
        let panel = NSOpenPanel()
        panel.message = scope.panelPrompt
        panel.prompt = "Grant Access"
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true

        switch scope {
        case .controlCenter:
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.directoryURL = scope.targetURL
        case .universalAccess:
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.directoryURL = scope.targetURL.deletingLastPathComponent()
            panel.nameFieldStringValue = scope.targetURL.lastPathComponent
        }

        NSApp.activate()
        guard panel.runModal() == .OK, let selectedURL = panel.url else {
            return false
        }

        do {
            let bookmark = try selectedURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: scope.bookmarkKey)
            return true
        } catch {
            return false
        }
    }

    /// Reads current read-only indicator status without mutating preferences.
    func status() -> ProtectionOverrideStatus {
        let apiAvailable = ProtectionOverrideBridge.isAvailable
        let ccTrackedData = readControlCenterTrackedData()
        let ccReadable = ccTrackedData != nil
        let axAllowed = ccTrackedData.flatMap {
            ControlCenterAllowlist.isBundleAllowed(
                fromTrackedData: $0,
                bundleID: AllowListPlanner.axVisualSupportAgentBundleID
            )
        }

        let uaDict = readUniversalAccessDictionary()
        let uaReadable = uaDict != nil
        let displayStateData = uaDict?[Self.uaDisplayKey] as? Data
        let clients = displayStateData.map(ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData:)) ?? []
        let hiddenClientsArray = (uaDict?[Self.uaHiddenKey] as? [String]) ?? []
        let hiddenClientsSet = Set(hiddenClientsArray.map(ControlCenterAllowlist.normalizeIdentityKey))

        var hiddenByClient: [String: Bool] = [:]
        var allKnownIDs = Set(clients.map(\.id))
        allKnownIDs.formUnion(hiddenClientsSet)
        if let ownID = Bundle.main.bundleIdentifier {
            allKnownIDs.insert(ownID)
        }

        for id in allKnownIDs.sorted() {
            if apiAvailable {
                let bridgeVal = ProtectionOverrideBridge.isLiveActivityHidden(clientID: id)
                hiddenByClient[id] = bridgeVal || hiddenClientsSet.contains(id)
            } else {
                hiddenByClient[id] = hiddenClientsSet.contains(id)
            }
        }

        let liveHidden = !hiddenClientsSet.isEmpty || hiddenByClient.values.contains(true)

        var notes: [String] = []
        if !apiAvailable {
            notes.append("Private Live Activity API unavailable on macOS \(macOSVersionString).")
        }
        if !ccReadable {
            notes.append("Control Center plist not readable yet.")
        }
        if !uaReadable {
            notes.append("Universal Access plist not readable yet.")
        }

        return ProtectionOverrideStatus(
            macOSVersion: macOSVersionString,
            apiAvailable: apiAvailable,
            controlCenterReadable: ccReadable,
            universalAccessReadable: uaReadable,
            liveActivityHidden: liveHidden,
            liveActivityHiddenByClient: hiddenByClient,
            axVisualIconAllowed: axAllowed,
            activeClients: clients,
            hasBackup: hasBackup,
            message: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }

    /// Saves original state (without clobbering an existing backup) and hides the indicator.
    func hide(additionalClients: [String] = []) -> Result<ProtectionOverrideStatus, Error> {
        let current = status()
        guard current.apiAvailable || current.controlCenterReadable else {
            return .failure(ProtectionOverrideError.apiUnavailable)
        }

        var targetIDs = Set(current.activeClients.map(\.id))
        if let ownID = Bundle.main.bundleIdentifier, !ownID.isEmpty {
            targetIDs.insert(ownID)
        }
        for raw in additionalClients {
            let norm = ControlCenterAllowlist.normalizeIdentityKey(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !norm.isEmpty {
                targetIDs.insert(norm)
            }
        }

        // Save backup only once so repeated hide() calls never overwrite originals.
        if loadBackup() == nil {
            var hiddenOriginals: [String: Bool] = [:]
            for id in targetIDs {
                hiddenOriginals[id] = current.liveActivityHiddenByClient[id] ?? false
            }
            let backup = BackupRecord(
                liveActivityHiddenByClient: hiddenOriginals,
                axVisualHadEntry: current.axVisualIconAllowed != nil,
                axVisualIsAllowed: current.axVisualIconAllowed,
                savedAt: Date()
            )
            saveBackup(backup)
        }

        var notes: [String] = []
        if current.apiAvailable {
            for id in targetIDs.sorted() {
                ProtectionOverrideBridge.setLiveActivityHidden(clientID: id, hidden: true)
            }
            ProtectionOverrideBridge.postDarwinNotification(Self.liveActivityNotify)
        } else {
            notes.append("Live Activity setter unavailable on this macOS build.")
        }

        if let trackedData = readControlCenterTrackedData() {
            if let updated = ControlCenterAllowlist.updatingTrackedData(
                trackedData,
                bundleID: AllowListPlanner.axVisualSupportAgentBundleID,
                isAllowed: false
            ) {
                if !writeControlCenterTrackedData(updated) {
                    notes.append("Could not update Control Center trackedApplications.")
                }
            } else {
                notes.append("Control Center trackedApplications had an unexpected format.")
            }
        } else {
            notes.append("Grant Control Center access in Settings -> Indicator to also hide the AXVisualSupportAgent fallback icon.")
        }

        var updatedStatus = status()
        if !notes.isEmpty {
            updatedStatus.message = notes.joined(separator: " ")
        }
        return .success(updatedStatus)
    }

    /// Restores exact backed-up state for the Live Activity pill and AXVisualSupportAgent icon.
    func restore() -> Result<ProtectionOverrideStatus, Error> {
        let backup = loadBackup()
        let current = status()
        var notes: [String] = []

        if current.apiAvailable {
            if let backup {
                for (clientID, originalHidden) in backup.liveActivityHiddenByClient.sorted(by: { $0.key < $1.key }) {
                    ProtectionOverrideBridge.setLiveActivityHidden(clientID: clientID, hidden: originalHidden)
                }
            } else {
                // Best-effort restore to visible when no backup exists.
                var fallbackIDs = Set(current.activeClients.map(\.id))
                if let ownID = Bundle.main.bundleIdentifier, !ownID.isEmpty {
                    fallbackIDs.insert(ownID)
                }
                fallbackIDs.formUnion(current.liveActivityHiddenByClient.keys)
                for clientID in fallbackIDs.sorted() {
                    ProtectionOverrideBridge.setLiveActivityHidden(clientID: clientID, hidden: false)
                }
                notes.append("No backup found; reset detected clients to visible.")
            }
            ProtectionOverrideBridge.postDarwinNotification(Self.liveActivityNotify)
        } else {
            notes.append("Live Activity setter unavailable on this macOS build.")
        }

        if let trackedData = readControlCenterTrackedData() {
            let restoreAllowed = backup?.axVisualIsAllowed ?? true
            if let updated = ControlCenterAllowlist.updatingTrackedData(
                trackedData,
                bundleID: AllowListPlanner.axVisualSupportAgentBundleID,
                isAllowed: restoreAllowed
            ) {
                if !writeControlCenterTrackedData(updated) {
                    notes.append("Could not restore Control Center trackedApplications.")
                }
            }
        } else if backup?.axVisualIsAllowed != nil {
            notes.append("Grant Control Center access in Settings -> Indicator to restore the AXVisualSupportAgent icon.")
        }

        clearBackup()

        var updatedStatus = status()
        if !notes.isEmpty {
            updatedStatus.message = notes.joined(separator: " ")
        }
        return .success(updatedStatus)
    }

    // MARK: - Scoped File & CFPreferences Access

    private func withScopedURL<T>(for scope: AccessScope, _ body: (URL) -> T?) -> T? {
        guard let bookmark = UserDefaults.standard.data(forKey: scope.bookmarkKey) else {
            return nil
        }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else {
            return nil
        }
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return body(url)
    }

    private func readControlCenterTrackedData() -> Data? {
        // 1. Security-scoped directory access.
        let scoped: Data? = withScopedURL(for: .controlCenter) { url in
            let plistURL = url.hasDirectoryPath
                ? url.appendingPathComponent("group.com.apple.controlcenter.plist")
                : url
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let tracked = plist[Self.ccTrackedKey] as? Data
            else { return nil }
            return tracked
        }
        if let scoped { return scoped }

        // 2. Direct file read if permitted.
        if let data = try? Data(contentsOf: Self.ccPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let tracked = plist[Self.ccTrackedKey] as? Data {
            return tracked
        }

        // 3. CFPreferences fallback.
        let domain = Self.ccDomainPath as CFString
        let key = Self.ccTrackedKey as CFString
        if let raw = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data {
            return raw
        }
        return nil
    }

    private func writeControlCenterTrackedData(_ data: Data) -> Bool {
        // Write via CFPreferences so cfprefsd stays coherent with Control Center.
        let domain = Self.ccDomainPath as CFString
        let key = Self.ccTrackedKey as CFString
        var wrote = false

        _ = withScopedURL(for: .controlCenter) { _ in
            CFPreferencesSetValue(key, data as CFData, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            wrote = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            return wrote
        }
        if wrote {
            return true
        }

        CFPreferencesSetValue(key, data as CFData, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private func readUniversalAccessDictionary() -> [String: Any]? {
        // 1. Security-scoped plist URL.
        let scoped: [String: Any]? = withScopedURL(for: .universalAccess) { url in
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
            else { return nil }
            return plist
        }
        if let scoped { return scoped }

        // 2. Direct read if permitted.
        if let data = try? Data(contentsOf: Self.uaPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            return plist
        }

        // 3. CFPreferences read for the two keys we inspect.
        let domain = Self.uaDomain as CFString
        var dict: [String: Any] = [:]
        if let display = CFPreferencesCopyValue(Self.uaDisplayKey as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
            dict[Self.uaDisplayKey] = display
        }
        if let hidden = CFPreferencesCopyValue(Self.uaHiddenKey as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
            dict[Self.uaHiddenKey] = hidden
        }
        return dict.isEmpty ? nil : dict
    }

    private func loadBackup() -> BackupRecord? {
        guard let data = UserDefaults.standard.data(forKey: Self.backupKey) else { return nil }
        return try? JSONDecoder().decode(BackupRecord.self, from: data)
    }

    private func saveBackup(_ record: BackupRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: Self.backupKey)
    }

    private func clearBackup() {
        UserDefaults.standard.removeObject(forKey: Self.backupKey)
    }
}
