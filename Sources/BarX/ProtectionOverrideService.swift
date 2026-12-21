import AppKit
import BarXCore
import CoreFoundation
import Darwin
import Foundation

struct ProtectionOverrideStatus: Sendable, Equatable {
    var macOSVersion: String
    var apiAvailable: Bool
    var controlCenterReadable: Bool
    var universalAccessReadable: Bool
    var universalAccessWritable: Bool
    var liveActivityHidden: Bool
    var liveActivityHiddenByClient: [String: Bool]
    var axVisualIconAllowed: Bool?
    var activeClients: [ProtectionClientInfo]
    var hasBackup: Bool
    var message: String?

    var toIPCPayload: IPCIndicatorPayload {
        IPCIndicatorPayload(
            available: apiAvailable || controlCenterReadable,
            hideEnabled: liveActivityHidden && (axVisualIconAllowed == false),
            activeClients: activeClients,
            message: message
        )
    }
}

enum PersistedClientsReadResult: Sendable, Equatable {
    case present([String])
    case keyAbsent
    case failed(String)
}

enum ProtectionOverrideError: LocalizedError {
    case apiUnavailable
    case controlCenterAccessDenied
    case universalAccessWriteDenied
    case backupMissing
    case malformedTrackedData
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            return "Protection Override API is not available on this macOS version."
        case .controlCenterAccessDenied:
            return "BarX does not have access to Control Center preferences. Grant scoped access in Settings -> Indicator."
        case .universalAccessWriteDenied:
            return "macOS blocked BarX from updating Universal Access preferences. Click Grant Universal Access Write... or enable BarX in System Settings > Privacy & Security > Full Disk Access, then toggle again."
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
                return "Allow BarX to update com.apple.universalaccess.plist so it can hide the Protection Override indicator."
            }
        }
    }

    private struct BackupRecord: Codable {
        var liveActivityHiddenByClient: [String: Bool]
        var axVisualHadEntry: Bool?
        var axVisualIsAllowed: Bool?
        var axVisualCurrentHostHadVisibleCC: Bool?
        var axVisualCurrentHostVisibleCC: Bool?
        var axVisualAnyHostHadVisibleCC: Bool?
        var axVisualAnyHostVisibleCC: Bool?
        var savedAt: Date
    }

    nonisolated static let uaDomain = "com.apple.universalaccess"
    nonisolated static let uaDisplayKey = "DisplayInUseState"
    nonisolated static let uaHiddenKey = "APIUsageLiveActivityHiddenClients"
    nonisolated static let axVisualVisibleKey = "NSStatusItem VisibleCC Item-0"
    nonisolated static let ccTrackedKey = "trackedApplications"
    nonisolated static let liveActivityNotify = "com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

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

    var hasExternalScriptBackup: Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/hide-ax-indicator/backup.json")
            .path
        return FileManager.default.fileExists(atPath: path)
    }

    var hasControlCenterAccess: Bool {
        guard let data = readControlCenterTrackedData(),
              ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: data) != nil
        else {
            return false
        }
        let fm = FileManager.default
        let checkPath = fm.fileExists(atPath: Self.ccPlistURL.path)
            ? Self.ccPlistURL.path
            : AccessScope.controlCenter.targetURL.path
        let directWritable = withScopedURL(for: .controlCenter) { _ in
            let fd = open(checkPath, O_RDWR)
            if fd >= 0 {
                close(fd)
                return true
            }
            return false
        } ?? {
            let fd = open(checkPath, O_RDWR)
            if fd >= 0 {
                close(fd)
                return true
            }
            return false
        }()
        return directWritable
    }

    var hasUniversalAccessWriteAccess: Bool {
        let path = Self.uaPlistURL.path
        let scopedWritable: Bool? = withScopedURL(for: .universalAccess) { _ in
            let fd = open(path, O_RDWR)
            if fd >= 0 {
                close(fd)
                return true
            }
            return false
        }
        if let scopedWritable {
            return scopedWritable
        }
        let fd = open(path, O_RDWR)
        if fd >= 0 {
            close(fd)
            return true
        }
        return false
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    var macOSVersionString: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Prompts the user for scoped access to either Control Center's Preferences directory
    /// or `com.apple.universalaccess.plist` using `NSOpenPanel`.
    @discardableResult
    func requestAccess(for scope: AccessScope) -> Bool {
        // Touch the target first so macOS can show the native App Data prompt.
        let probePath: String
        let probeFlags: Int32
        switch scope {
        case .controlCenter:
            let fm = FileManager.default
            probePath = fm.fileExists(atPath: Self.ccPlistURL.path) ? Self.ccPlistURL.path : scope.targetURL.path
            probeFlags = O_RDONLY
        case .universalAccess:
            probePath = Self.uaPlistURL.path
            probeFlags = O_RDWR
        }
        let fd = open(probePath, probeFlags)
        if fd >= 0 {
            close(fd)
        }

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
            panel.directoryURL = scope.targetURL.deletingLastPathComponent()
        case .universalAccess:
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.directoryURL = scope.targetURL
            panel.nameFieldStringValue = scope.targetURL.lastPathComponent
        }

        NSApp.activate()
        guard panel.runModal() == .OK, let selectedURL = panel.url else {
            return false
        }

        let normalizedSelected = selectedURL.standardizedFileURL.resolvingSymlinksInPath()
        let normalizedExpected = scope.targetURL.standardizedFileURL.resolvingSymlinksInPath()
        guard normalizedSelected == normalizedExpected else {
            return false
        }

        let bookmark = (try? selectedURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )) ?? (try? selectedURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ))
        guard let bookmark else {
            return false
        }
        UserDefaults.standard.set(bookmark, forKey: scope.bookmarkKey)
        return true
    }

    /// Reads current read-only indicator status without mutating preferences.
    func status() -> ProtectionOverrideStatus {
        buildStatus(persistedResult: Self.readPersistedHiddenClientsViaDefaults())
    }

    /// Reads indicator status without blocking the main actor on `defaults export`.
    func statusAsync() async -> ProtectionOverrideStatus {
        let persistedResult = await Task.detached(priority: .userInitiated) {
            Self.readPersistedHiddenClientsViaDefaults()
        }.value
        return buildStatus(persistedResult: persistedResult)
    }

    private func buildStatus(persistedResult: PersistedClientsReadResult) -> ProtectionOverrideStatus {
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
        let uaWritable = hasUniversalAccessWriteAccess
        let displayStateData = uaDict?[Self.uaDisplayKey] as? Data
        let clients = displayStateData.map(ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData:)) ?? []
        let hiddenClientsSet: Set<String>
        var readFailureNote: String?
        switch persistedResult {
        case let .present(list):
            hiddenClientsSet = Set(list)
        case .keyAbsent:
            hiddenClientsSet = []
        case let .failed(err):
            hiddenClientsSet = []
            readFailureNote = "Could not verify persisted Universal Access clients: \(err)"
        }

        var hiddenByClient: [String: Bool] = [:]
        var allKnownIDs = Set(clients.map(\.id))
        allKnownIDs.formUnion(hiddenClientsSet)
        if let ownID = Bundle.main.bundleIdentifier {
            allKnownIDs.insert(ownID)
        }

        for id in allKnownIDs.sorted() {
            hiddenByClient[id] = hiddenClientsSet.contains(id)
        }

        let liveHidden = !clients.isEmpty
            ? clients.allSatisfy { hiddenClientsSet.contains($0.id) }
            : !hiddenClientsSet.isEmpty

        var notes: [String] = []
        if !apiAvailable {
            notes.append("Private Live Activity API unavailable on macOS \(macOSVersionString).")
        }
        if !ccReadable {
            notes.append("Control Center plist not readable yet.")
        }
        if !uaReadable {
            notes.append("Universal Access plist not readable yet.")
        } else if !uaWritable {
            notes.append("Universal Access preferences appear read-only for BarX; grant write access or Full Disk Access to hide the blue pill.")
        }
        if let readFailureNote {
            notes.append(readFailureNote)
        }

        return ProtectionOverrideStatus(
            macOSVersion: macOSVersionString,
            apiAvailable: apiAvailable,
            controlCenterReadable: ccReadable,
            universalAccessReadable: uaReadable,
            universalAccessWritable: uaWritable,
            liveActivityHidden: liveHidden,
            liveActivityHiddenByClient: hiddenByClient,
            axVisualIconAllowed: axAllowed,
            activeClients: clients,
            hasBackup: hasBackup,
            message: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }

    /// Saves or extends backup before mutating preferences, hides the indicator, and verifies every write.
    func hideAsync(additionalClients: [String] = []) async -> Result<ProtectionOverrideStatus, Error> {
        let initialPersisted = await Task.detached(priority: .userInitiated) {
            Self.readPersistedHiddenClientsViaDefaults()
        }.value
        if case let .failed(reason) = initialPersisted {
            return .failure(ProtectionOverrideError.writeFailed("Could not read current Universal Access preferences: \(reason)"))
        }

        let current = buildStatus(persistedResult: initialPersisted)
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

        // Save or extend the backup BEFORE any preference mutation.
        let createdFreshBackup: Bool
        if var existing = loadBackup() {
            createdFreshBackup = false
            var changed = false
            for id in targetIDs where existing.liveActivityHiddenByClient[id] == nil {
                existing.liveActivityHiddenByClient[id] = current.liveActivityHiddenByClient[id] ?? false
                changed = true
            }
            if changed {
                guard saveBackup(existing) else {
                    return .failure(ProtectionOverrideError.writeFailed("Could not persist backup before updating preferences."))
                }
            }
        } else {
            createdFreshBackup = true
            var hiddenOriginals: [String: Bool] = [:]
            for id in targetIDs {
                hiddenOriginals[id] = current.liveActivityHiddenByClient[id] ?? false
            }
            let curHostVal = readAXVisualVisibleCC(host: kCFPreferencesCurrentHost)
            let anyHostVal = readAXVisualVisibleCC(host: kCFPreferencesAnyHost)
            let backup = BackupRecord(
                liveActivityHiddenByClient: hiddenOriginals,
                axVisualHadEntry: current.axVisualIconAllowed != nil,
                axVisualIsAllowed: current.axVisualIconAllowed,
                axVisualCurrentHostHadVisibleCC: curHostVal.exists,
                axVisualCurrentHostVisibleCC: curHostVal.value,
                axVisualAnyHostHadVisibleCC: anyHostVal.exists,
                axVisualAnyHostVisibleCC: anyHostVal.value,
                savedAt: Date()
            )
            guard saveBackup(backup) else {
                return .failure(ProtectionOverrideError.writeFailed("Could not persist backup before updating preferences."))
            }
        }

        var notes: [String] = []
        let sortedTargets = targetIDs.sorted()
        let newlyHidPill = !current.liveActivityHidden

        if current.apiAvailable {
            let verification = await withOptionalScopedURLAsync(for: .universalAccess) {
                for id in sortedTargets {
                    ProtectionOverrideBridge.setLiveActivityHidden(clientID: id, hidden: true)
                }
                let afterAPI = await Task.detached(priority: .userInitiated) {
                    Self.readPersistedHiddenClientsViaDefaults()
                }.value
                var persistedList: [String] = []
                switch afterAPI {
                case let .present(list):
                    persistedList = list
                case .keyAbsent:
                    persistedList = []
                case let .failed(reason):
                    return PersistedClientsReadResult.failed(reason)
                }
                let missing = sortedTargets.filter { !persistedList.contains($0) }
                if !missing.isEmpty {
                    var merged = persistedList
                    for id in sortedTargets where !merged.contains(id) {
                        merged.append(id)
                    }
                    _ = await Task.detached(priority: .userInitiated) {
                        Self.writeHiddenClientsViaDefaults(merged)
                    }.value
                    return await Task.detached(priority: .userInitiated) {
                        Self.readPersistedHiddenClientsViaDefaults()
                    }.value
                }
                return PersistedClientsReadResult.present(persistedList)
            }

            guard case let .present(persistedAfterWrite) = verification,
                  !sortedTargets.contains(where: { !persistedAfterWrite.contains($0) })
            else {
                // If this was a fresh backup and nothing persisted to Universal Access, remove the untouched backup.
                if createdFreshBackup,
                   case let .present(checkList) = verification,
                   !sortedTargets.contains(where: { checkList.contains($0) }) {
                    clearBackup()
                } else if createdFreshBackup,
                          case .keyAbsent = verification {
                    clearBackup()
                }
                return .failure(ProtectionOverrideError.universalAccessWriteDenied)
            }

            ProtectionOverrideBridge.postDarwinNotification(Self.liveActivityNotify)
            if newlyHidPill {
                // Let AXVisualSupportAgent dismiss the pill and register its fallback item before Control Center hides it.
                try? await Task.sleep(for: .milliseconds(150))
            }
        } else {
            notes.append("Live Activity setter unavailable on this macOS build.")
        }

        // Hide the fallback white AXVisualSupportAgent icon in both currentHost and anyHost scopes.
        if !writeAXVisualVisibleCC(false, host: kCFPreferencesCurrentHost)
            || !writeAXVisualVisibleCC(false, host: kCFPreferencesAnyHost) {
            return .failure(ProtectionOverrideError.writeFailed("Could not update AXVisualSupportAgent menu bar visibility flags."))
        }

        if let trackedData = readControlCenterTrackedData() {
            let wasAlreadyDisallowed = ControlCenterAllowlist.isBundleAllowed(
                fromTrackedData: trackedData,
                bundleID: AllowListPlanner.axVisualSupportAgentBundleID
            ) == false
            if wasAlreadyDisallowed && newlyHidPill,
               let bounced = ControlCenterAllowlist.updatingTrackedData(
                   trackedData,
                   bundleID: AllowListPlanner.axVisualSupportAgentBundleID,
                   isAllowed: true
               ) {
                _ = writeControlCenterTrackedData(
                    bounced,
                    expectedStates: [AllowListPlanner.axVisualSupportAgentBundleID: true]
                )
                try? await Task.sleep(for: .milliseconds(400))
            }
            guard let freshTrackedData = readControlCenterTrackedData(),
                  let updated = ControlCenterAllowlist.updatingTrackedData(
                      freshTrackedData,
                      bundleID: AllowListPlanner.axVisualSupportAgentBundleID,
                      isAllowed: false
                  )
            else {
                return .failure(ProtectionOverrideError.malformedTrackedData)
            }
            if !writeControlCenterTrackedData(
                updated,
                expectedStates: [AllowListPlanner.axVisualSupportAgentBundleID: false]
            ) {
                return .failure(ProtectionOverrideError.writeFailed("Could not update Control Center trackedApplications."))
            }
        } else if !current.apiAvailable {
            return .failure(ProtectionOverrideError.controlCenterAccessDenied)
        } else {
            notes.append("Grant Control Center access in Settings -> Indicator to also hide the AXVisualSupportAgent fallback icon.")
        }

        var updatedStatus = await statusAsync()
        if !notes.isEmpty {
            updatedStatus.message = notes.joined(separator: " ")
        }
        return .success(updatedStatus)
    }

    /// Restores exact backed-up state for the Live Activity pill and AXVisualSupportAgent icon.
    /// Refuses to mutate preferences when no backup exists.
    func restoreAsync() async -> Result<ProtectionOverrideStatus, Error> {
        guard let backup = loadBackup() else {
            return .failure(ProtectionOverrideError.backupMissing)
        }

        let current = await statusAsync()
        var failures: [String] = []

        if current.apiAvailable {
            var shouldBeHidden = Set<String>()
            var shouldBeVisible = Set<String>()
            for (clientID, originalHidden) in backup.liveActivityHiddenByClient {
                if originalHidden {
                    shouldBeHidden.insert(clientID)
                } else {
                    shouldBeVisible.insert(clientID)
                }
            }

            let verification = await withOptionalScopedURLAsync(for: .universalAccess) { () -> PersistedClientsReadResult in
                for (clientID, originalHidden) in backup.liveActivityHiddenByClient.sorted(by: { $0.key < $1.key }) {
                    ProtectionOverrideBridge.setLiveActivityHidden(clientID: clientID, hidden: originalHidden)
                }
                let currentRead = await Task.detached(priority: .userInitiated) {
                    Self.readPersistedHiddenClientsViaDefaults()
                }.value
                let persisted: [String]
                switch currentRead {
                case let .present(list):
                    persisted = list
                case .keyAbsent:
                    persisted = []
                case let .failed(reason):
                    return .failed(reason)
                }
                let mismatch = backup.liveActivityHiddenByClient.contains { id, originalHidden in
                    persisted.contains(id) != originalHidden
                }
                if mismatch {
                    let desired = persisted.filter { id in
                        backup.liveActivityHiddenByClient[id] ?? true
                    } + shouldBeHidden.filter { !persisted.contains($0) }.sorted()
                    _ = await Task.detached(priority: .userInitiated) {
                        if desired.isEmpty {
                            return Self.deleteHiddenClientsViaDefaults() || Self.writeHiddenClientsViaDefaults([])
                        }
                        return Self.writeHiddenClientsViaDefaults(desired)
                    }.value
                }
                return await Task.detached(priority: .userInitiated) {
                    Self.readPersistedHiddenClientsViaDefaults()
                }.value
            }

            switch verification {
            case let .present(persisted):
                let visibleViolation = shouldBeVisible.contains { persisted.contains($0) }
                let hiddenViolation = shouldBeHidden.contains { !persisted.contains($0) }
                if visibleViolation || hiddenViolation {
                    return .failure(ProtectionOverrideError.universalAccessWriteDenied)
                }
            case .keyAbsent:
                if !shouldBeHidden.isEmpty {
                    return .failure(ProtectionOverrideError.universalAccessWriteDenied)
                }
            case let .failed(reason):
                return .failure(ProtectionOverrideError.writeFailed("Could not verify restored Universal Access preferences: \(reason)"))
            }

            ProtectionOverrideBridge.postDarwinNotification(Self.liveActivityNotify)
        } else {
            failures.append("Live Activity setter unavailable on this macOS build.")
        }

        // Restore AXVisualSupportAgent menu bar visibility flags in both hosts.
        let curTarget: Bool? = (backup.axVisualCurrentHostHadVisibleCC == true) ? backup.axVisualCurrentHostVisibleCC : nil
        let anyTarget: Bool? = (backup.axVisualAnyHostHadVisibleCC == true) ? backup.axVisualAnyHostVisibleCC : nil
        if !writeAXVisualVisibleCC(curTarget, host: kCFPreferencesCurrentHost) {
            failures.append("Could not restore AXVisualSupportAgent currentHost visibility flag.")
        }
        if !writeAXVisualVisibleCC(anyTarget, host: kCFPreferencesAnyHost) {
            failures.append("Could not restore AXVisualSupportAgent anyHost visibility flag.")
        }

        if let trackedData = readControlCenterTrackedData() {
            if backup.axVisualHadEntry == false {
                if let updated = ControlCenterAllowlist.removingTrackedEntries(
                    trackedData,
                    bundleIDs: [AllowListPlanner.axVisualSupportAgentBundleID]
                ) {
                    if !writeControlCenterTrackedData(
                        updated,
                        expectedStates: [AllowListPlanner.axVisualSupportAgentBundleID: nil]
                    ) {
                        failures.append("Could not remove BarX-created AXVisualSupportAgent Control Center entry.")
                    }
                } else {
                    failures.append("Control Center trackedApplications had an unexpected format.")
                }
            } else {
                let restoreAllowed = backup.axVisualIsAllowed ?? true
                if let updated = ControlCenterAllowlist.updatingTrackedData(
                    trackedData,
                    bundleID: AllowListPlanner.axVisualSupportAgentBundleID,
                    isAllowed: restoreAllowed
                ) {
                    if !writeControlCenterTrackedData(
                        updated,
                        expectedStates: [AllowListPlanner.axVisualSupportAgentBundleID: restoreAllowed]
                    ) {
                        failures.append("Could not restore Control Center trackedApplications.")
                    }
                } else {
                    failures.append("Control Center trackedApplications had an unexpected format.")
                }
            }
        } else if backup.axVisualHadEntry != nil {
            failures.append("Grant Control Center access in Settings -> Indicator to restore the AXVisualSupportAgent icon.")
        }

        guard failures.isEmpty else {
            // Keep the backup intact so the user can retry once access/state is fixed.
            return .failure(ProtectionOverrideError.writeFailed(failures.joined(separator: " ")))
        }

        clearBackup()
        return .success(await statusAsync())
    }

    // MARK: - Scoped File & CFPreferences Access

    private func withOptionalScopedURLAsync<T>(for scope: AccessScope, _ body: () async -> T) async -> T {
        guard let bookmark = UserDefaults.standard.data(forKey: scope.bookmarkKey) else {
            return await body()
        }
        var stale = false
        var usedSecurityScope = true
        var resolved = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        if resolved == nil {
            usedSecurityScope = false
            resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        guard let url = resolved else {
            return await body()
        }
        let started = usedSecurityScope ? url.startAccessingSecurityScopedResource() : false
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return await body()
    }

    private func withScopedURL<T>(for scope: AccessScope, _ body: (URL) -> T?) -> T? {
        guard let bookmark = UserDefaults.standard.data(forKey: scope.bookmarkKey) else {
            return nil
        }
        var stale = false
        var usedSecurityScope = true
        var resolved = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        if resolved == nil {
            usedSecurityScope = false
            resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        guard let url = resolved else {
            return nil
        }
        let started = usedSecurityScope ? url.startAccessingSecurityScopedResource() : false
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return body(url)
    }

    func readControlCenterTrackedData() -> Data? {
        // 1. Prefer CFPreferences when readable so we observe live cfprefsd state over stale disk snapshots.
        let canReadViaCF: Bool = withScopedURL(for: .controlCenter) { url in
            let plistURL = url.hasDirectoryPath
                ? url.appendingPathComponent("group.com.apple.controlcenter.plist")
                : url
            if FileManager.default.isReadableFile(atPath: plistURL.path) {
                let domain = Self.ccDomainPath as CFString
                let key = Self.ccTrackedKey as CFString
                CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                return CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) != nil
            }
            return false
        } ?? false
        if canReadViaCF || FileManager.default.isReadableFile(atPath: Self.ccPlistURL.path) {
            let domain = Self.ccDomainPath as CFString
            let key = Self.ccTrackedKey as CFString
            CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            if let raw = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data {
                return raw
            }
        }

        // 2. Security-scoped directory file fallback.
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

        // 3. Direct file read fallback if permitted.
        if let data = try? Data(contentsOf: Self.ccPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let tracked = plist[Self.ccTrackedKey] as? Data {
            return tracked
        }

        return nil
    }

    private func readAXVisualVisibleCC(host: CFString) -> (exists: Bool, value: Bool?) {
        let domain = AllowListPlanner.axVisualSupportAgentBundleID as CFString
        let key = Self.axVisualVisibleKey as CFString
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, host)
        guard let raw = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, host) else {
            return (false, nil)
        }
        return (true, raw as? Bool)
    }

    @discardableResult
    private func writeAXVisualVisibleCC(_ value: Bool?, host: CFString) -> Bool {
        let domain = AllowListPlanner.axVisualSupportAgentBundleID as CFString
        let key = Self.axVisualVisibleKey as CFString
        CFPreferencesSetValue(key, value.map { $0 as CFBoolean }, domain, kCFPreferencesCurrentUser, host)
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, host)
    }

    nonisolated private static func readPersistedHiddenClientsViaDefaults() -> PersistedClientsReadResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = ["export", uaDomain, "-"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return .failed("Could not launch defaults: \(error.localizedDescription)")
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failed(errText.isEmpty ? "defaults export exited with status \(proc.terminationStatus)" : errText)
        }
        guard !data.isEmpty else {
            return .keyAbsent
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return .failed("Malformed plist from defaults export")
        }
        guard let rawValue = plist[uaHiddenKey] else {
            return .keyAbsent
        }
        guard let list = rawValue as? [String] else {
            return .failed("Unexpected type for \(uaHiddenKey)")
        }
        return .present(list.map(ControlCenterAllowlist.normalizeIdentityKey))
    }

    @discardableResult
    nonisolated private static func writeHiddenClientsViaDefaults(_ clients: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = ["write", uaDomain, uaHiddenKey, "-array"] + clients
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return false
        }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    @discardableResult
    nonisolated private static func deleteHiddenClientsViaDefaults() -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = ["delete", uaDomain, uaHiddenKey]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return false
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
            return true
        }
        let errText = String(data: errData, encoding: .utf8)?.lowercased() ?? ""
        return errText.contains("does not exist")
            || errText.contains("doesn't exist")
            || errText.contains("could not find")
            || errText.contains("cannot find")
            || errText.contains("no such key")
    }

    nonisolated private static func readControlCenterTrackedDataViaDefaults(domainPath: String) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = ["export", domainPath, "-"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let tracked = plist[ccTrackedKey] as? Data
        else {
            return nil
        }
        return tracked
    }

    func writeControlCenterTrackedData(_ data: Data, expectedStates: [String: Bool?] = [:]) -> Bool {
        // Write via CFPreferences so cfprefsd stays coherent with Control Center.
        let domain = Self.ccDomainPath as CFString
        let key = Self.ccTrackedKey as CFString
        var wrote = false

        _ = withScopedURL(for: .controlCenter) { _ in
            CFPreferencesSetValue(key, data as CFData, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            wrote = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            return wrote
        }
        if !wrote {
            CFPreferencesSetValue(key, data as CFData, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            wrote = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        guard wrote else {
            return false
        }
        if !expectedStates.isEmpty {
            guard let verified = Self.readControlCenterTrackedDataViaDefaults(domainPath: Self.ccDomainPath),
                  ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: verified) != nil
            else {
                return false
            }
            for (bundleID, expectedAllowed) in expectedStates {
                let actual = ControlCenterAllowlist.isBundleAllowed(fromTrackedData: verified, bundleID: bundleID)
                if actual != expectedAllowed {
                    return false
                }
            }
        }
        return true
    }

    private func readUniversalAccessDictionary() -> [String: Any]? {
        let hasScopedAccess: Bool = withScopedURL(for: .universalAccess) { url in
            FileManager.default.isReadableFile(atPath: url.path)
        } ?? false
        let isReadable = hasScopedAccess || FileManager.default.isReadableFile(atPath: Self.uaPlistURL.path)

        // 1. Prefer CFPreferences when readable so we observe live cfprefsd state over stale disk snapshots.
        if isReadable {
            let domain = Self.uaDomain as CFString
            CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            var dict: [String: Any] = [:]
            if let display = CFPreferencesCopyValue(Self.uaDisplayKey as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
                dict[Self.uaDisplayKey] = display
            }
            if let hidden = CFPreferencesCopyValue(Self.uaHiddenKey as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
                dict[Self.uaHiddenKey] = hidden
            }
            if !dict.isEmpty {
                return dict
            }
        }

        // 2. Security-scoped plist URL fallback.
        let scoped: [String: Any]? = withScopedURL(for: .universalAccess) { url in
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
            else { return nil }
            return plist
        }
        if let scoped { return scoped }

        // 3. Direct file read fallback if permitted.
        if let data = try? Data(contentsOf: Self.uaPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            return plist
        }

        return nil
    }

    private func loadBackup() -> BackupRecord? {
        guard let data = UserDefaults.standard.data(forKey: Self.backupKey) else { return nil }
        return try? JSONDecoder().decode(BackupRecord.self, from: data)
    }

    @discardableResult
    private func saveBackup(_ record: BackupRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        UserDefaults.standard.set(data, forKey: Self.backupKey)
        return true
    }

    private func clearBackup() {
        UserDefaults.standard.removeObject(forKey: Self.backupKey)
    }
}
