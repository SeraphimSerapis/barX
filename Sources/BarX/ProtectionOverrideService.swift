import AppKit
import BarXCore
import CoreFoundation
import Darwin
import Foundation
import os
import Security

struct ProtectionOverrideStatus: Sendable, Equatable {
    var macOSVersion: String
    var apiAvailable: Bool
    var controlCenterReadable: Bool
    var universalAccessReadable: Bool
    var universalAccessWritable: Bool
    var liveActivityHidden: Bool
    var liveActivityHiddenByClient: [String: Bool]
    var axVisualIconAllowed: Bool?
    var fallbackIconLockedByOS: Bool
    var activeClients: [ProtectionClientInfo]
    var hasBackup: Bool
    var message: String?

    var toIPCPayload: IPCIndicatorPayload {
        IPCIndicatorPayload(
            available: apiAvailable || (!fallbackIconLockedByOS && controlCenterReadable),
            hideEnabled: fallbackIconLockedByOS ? liveActivityHidden : (liveActivityHidden && axVisualIconAllowed == false),
            activeClients: activeClients,
            message: message,
            liveActivityHidden: liveActivityHidden,
            fallbackIconLockedByOS: fallbackIconLockedByOS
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

    nonisolated static let uaDomain = "com.apple.universalaccess"
    nonisolated static let uaDisplayKey = "DisplayInUseState"
    nonisolated static let uaHiddenKey = "APIUsageLiveActivityHiddenClients"
    nonisolated static let axVisualVisibleKey = "NSStatusItem VisibleCC Item-0"
    nonisolated static let ccTrackedKey = "trackedApplications"
    nonisolated static let liveActivityNotify = "com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

    nonisolated static let axVisualSupportAgentAppURL = URL(
        fileURLWithPath: "/System/Library/PrivateFrameworks/UniversalAccess.framework/Versions/A/Resources/AXVisualSupportAgent.app"
    )

    /// Returns true on macOS 27.4+ where AXVisualSupportAgent holds private entitlements
    /// that bypass Control Center's trackedApplications allow-list and prevent rootless hiding.
    nonisolated static let isAXVisualFallbackLockedByOS: Bool = {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(axVisualSupportAgentAppURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode
        else {
            return false
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        else {
            return false
        }
        return (entitlements["com.apple.private.menubar.allow"] as? Bool == true)
            || (entitlements["com.apple.private.menubar.disable-user-hiding"] as? Bool == true)
    }()

    private static let legacyBackupKey = "protectionOverride.backup"
    private let backupStore: IndicatorBackupStore

    init(backupStore: IndicatorBackupStore = IndicatorBackupStore()) {
        self.backupStore = backupStore
    }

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

    var isControlCenterPlistWritable: Bool {
        let fm = FileManager.default
        let checkPath = fm.fileExists(atPath: Self.ccPlistURL.path)
            ? Self.ccPlistURL.path
            : AccessScope.controlCenter.targetURL.path
        return withScopedURL(for: .controlCenter) { _ in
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
    }

    var hasControlCenterAccess: Bool {
        guard let data = readControlCenterTrackedData(),
              ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: data) != nil
        else {
            return false
        }
        return isControlCenterPlistWritable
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
            panel.directoryURL = scope.targetURL.deletingLastPathComponent()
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

    /// Returns a fast initial status without spawning `defaults` on the main actor.
    func initialPlaceholderStatus() -> ProtectionOverrideStatus {
        buildStatus(persistedResult: .keyAbsent)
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

        let fallbackLocked = Self.isAXVisualFallbackLockedByOS
        var notes: [String] = []
        if !apiAvailable {
            notes.append("Private Live Activity API unavailable on macOS \(macOSVersionString).")
        }
        if !fallbackLocked && !ccReadable {
            notes.append("Control Center plist not readable yet.")
        }
        if !uaReadable {
            notes.append("Universal Access plist not readable yet.")
        } else if !uaWritable {
            notes.append("Universal Access preferences appear read-only for BarX; grant write access or Full Disk Access to hide the blue pill.")
        }
        if fallbackLocked {
            if liveHidden {
                notes.append("Blue Live Activity pill is hidden. macOS 27.4+ enforces the monochrome AXVisualSupportAgent fallback icon (com.apple.private.menubar.allow) and does not allow hiding it rootless.")
            } else {
                notes.append("On macOS 27.4+, hiding removes the blue Live Activity pill, while macOS enforces the smaller white AXVisualSupportAgent fallback icon and cannot hide it rootless.")
            }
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
            fallbackIconLockedByOS: fallbackLocked,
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
        if current.fallbackIconLockedByOS {
            guard current.apiAvailable else {
                return .failure(ProtectionOverrideError.apiUnavailable)
            }
        } else {
            guard current.apiAvailable || current.controlCenterReadable else {
                return .failure(ProtectionOverrideError.apiUnavailable)
            }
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

        let sortedTargets = targetIDs.sorted()
        let persistedBeforeRun: [String]
        let hadHiddenKeyBeforeRun: Bool
        switch initialPersisted {
        case let .present(list):
            persistedBeforeRun = IndicatorBackup.dedupePreservingOrder(list)
            hadHiddenKeyBeforeRun = true
        case .keyAbsent:
            persistedBeforeRun = []
            hadHiddenKeyBeforeRun = false
        case let .failed(reason):
            return .failure(ProtectionOverrideError.writeFailed("Could not read current Universal Access preferences: \(reason)"))
        }
        let persistedBeforeSet = Set(persistedBeforeRun)

        // Save or extend the shared backup BEFORE any preference mutation.
        let createdFreshBackup: Bool
        if var existing = loadBackup() {
            createdFreshBackup = false
            let existingHiddenSet = Set((existing.universalaccess.hidden_clients ?? []).map(ControlCenterAllowlist.normalizeIdentityKey))
            var added = existing.universalaccess.added_clients ?? []
            var addedSet = Set(added.map(ControlCenterAllowlist.normalizeIdentityKey))
            var changed = false
            for id in sortedTargets where !existingHiddenSet.contains(id) && !addedSet.contains(id) && !persistedBeforeSet.contains(id) {
                added.append(id)
                addedSet.insert(id)
                changed = true
            }
            if changed {
                existing.universalaccess.added_clients = added
                guard saveBackup(existing) else {
                    return .failure(ProtectionOverrideError.writeFailed("Could not persist backup before updating preferences."))
                }
            }
        } else {
            createdFreshBackup = true
            let added = sortedTargets.filter { !persistedBeforeSet.contains($0) }
            let backup: IndicatorBackup
            if current.fallbackIconLockedByOS {
                backup = IndicatorBackup(
                    version: 1,
                    mode: "live",
                    universalaccess: .init(
                        had_hidden_clients: hadHiddenKeyBeforeRun,
                        hidden_clients: hadHiddenKeyBeforeRun ? persistedBeforeRun : nil,
                        added_clients: added
                    ),
                    axvisual_currenthost: .init(managed: false, had_visible_cc: false, visible_cc: nil),
                    axvisual_anyhost: .init(managed: false, had_visible_cc: false, visible_cc: nil),
                    controlcenter: .init(managed: false, had_tracked_applications: false, had_entry: false)
                )
            } else {
                let curHostVal = readAXVisualVisibleCC(host: kCFPreferencesCurrentHost)
                let anyHostVal = readAXVisualVisibleCC(host: kCFPreferencesAnyHost)
                backup = IndicatorBackup(
                    version: 1,
                    mode: "live",
                    universalaccess: .init(
                        had_hidden_clients: hadHiddenKeyBeforeRun,
                        hidden_clients: hadHiddenKeyBeforeRun ? persistedBeforeRun : nil,
                        added_clients: added
                    ),
                    axvisual_currenthost: .init(
                        managed: true,
                        had_visible_cc: curHostVal.exists,
                        visible_cc: (curHostVal.exists ? curHostVal.value : nil).flatMap(EncodedPlistValue.encodeBool)
                    ),
                    axvisual_anyhost: .init(
                        managed: true,
                        had_visible_cc: anyHostVal.exists,
                        visible_cc: (anyHostVal.exists ? anyHostVal.value : nil).flatMap(EncodedPlistValue.encodeBool)
                    ),
                    controlcenter: .init(
                        managed: true,
                        had_tracked_applications: current.controlCenterReadable,
                        had_entry: current.axVisualIconAllowed != nil,
                        entry_index: nil,
                        entry_is_allowed: current.axVisualIconAllowed,
                        entry_key: nil,
                        entry_value: nil
                    )
                )
            }
            guard saveBackup(backup) else {
                return .failure(ProtectionOverrideError.writeFailed("Could not persist backup before updating preferences."))
            }
        }

        var notes: [String] = []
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
            if newlyHidPill && !current.fallbackIconLockedByOS {
                // Let AXVisualSupportAgent dismiss the pill and register its fallback item before Control Center hides it.
                try? await Task.sleep(for: .milliseconds(150))
            }
        } else {
            notes.append("Live Activity setter unavailable on this macOS build.")
        }

        if !current.fallbackIconLockedByOS {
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
                    _ = await writeControlCenterTrackedDataAsync(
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
                if !(await writeControlCenterTrackedDataAsync(
                    updated,
                    expectedStates: [AllowListPlanner.axVisualSupportAgentBundleID: false]
                )) {
                    return .failure(ProtectionOverrideError.writeFailed("Could not update Control Center trackedApplications."))
                }
            } else if !current.apiAvailable {
                return .failure(ProtectionOverrideError.controlCenterAccessDenied)
            } else {
                notes.append("Grant Control Center access in Settings -> Indicator to also hide the AXVisualSupportAgent fallback icon.")
            }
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
            let initialRead = await Task.detached(priority: .userInitiated) {
                Self.readPersistedHiddenClientsViaDefaults()
            }.value
            let currentPersisted: [String]
            switch initialRead {
            case let .present(list):
                currentPersisted = list
            case .keyAbsent:
                currentPersisted = []
            case let .failed(reason):
                return .failure(ProtectionOverrideError.writeFailed("Could not read Universal Access preferences: \(reason)"))
            }

            let plan = IndicatorBackup.computeRestoredClients(
                currentPersisted: currentPersisted,
                section: backup.universalaccess
            )
            let targetSet = Set(plan.targetIDs)
            let unhideSet = Set(plan.unhideIDs)

            let verification = await withOptionalScopedURLAsync(for: .universalAccess) { () -> PersistedClientsReadResult in
                for clientID in plan.unhideIDs {
                    ProtectionOverrideBridge.setLiveActivityHidden(clientID: clientID, hidden: false)
                }
                for clientID in plan.targetIDs {
                    ProtectionOverrideBridge.setLiveActivityHidden(clientID: clientID, hidden: true)
                }
                let afterAPI = await Task.detached(priority: .userInitiated) {
                    Self.readPersistedHiddenClientsViaDefaults()
                }.value
                let persisted: [String]
                switch afterAPI {
                case let .present(list):
                    persisted = list
                case .keyAbsent:
                    persisted = []
                case let .failed(reason):
                    return .failed(reason)
                }
                let persistedSet = Set(persisted)
                let mismatch = !targetSet.isSubset(of: persistedSet) || !unhideSet.isDisjoint(with: persistedSet)
                if mismatch {
                    _ = await Task.detached(priority: .userInitiated) {
                        if plan.targetIDs.isEmpty {
                            if plan.shouldDeleteKeyWhenEmpty {
                                return Self.deleteHiddenClientsViaDefaults() || Self.writeHiddenClientsViaDefaults([])
                            }
                            return Self.writeHiddenClientsViaDefaults([])
                        }
                        return Self.writeHiddenClientsViaDefaults(plan.targetIDs)
                    }.value
                }
                return await Task.detached(priority: .userInitiated) {
                    Self.readPersistedHiddenClientsViaDefaults()
                }.value
            }

            switch verification {
            case let .present(persisted):
                let persistedSet = Set(persisted)
                if !targetSet.isSubset(of: persistedSet) || !unhideSet.isDisjoint(with: persistedSet) {
                    return .failure(ProtectionOverrideError.universalAccessWriteDenied)
                }
            case .keyAbsent:
                if !targetSet.isEmpty {
                    return .failure(ProtectionOverrideError.universalAccessWriteDenied)
                }
            case let .failed(reason):
                return .failure(ProtectionOverrideError.writeFailed("Could not verify restored Universal Access preferences: \(reason)"))
            }

            ProtectionOverrideBridge.postDarwinNotification(Self.liveActivityNotify)
        } else {
            failures.append("Live Activity setter unavailable on this macOS build.")
        }

        // Restore AXVisualSupportAgent menu bar visibility flags only if this backup recorded them.
        if backup.isAXVisualCurrentHostManaged {
            let curTarget: Bool? = backup.axvisual_currenthost.had_visible_cc
                ? backup.axvisual_currenthost.visible_cc?.decodeBool()
                : nil
            if !writeAXVisualVisibleCC(curTarget, host: kCFPreferencesCurrentHost) {
                failures.append("Could not restore AXVisualSupportAgent currentHost visibility flag.")
            }
        }
        if backup.isAXVisualAnyHostManaged {
            let anyTarget: Bool? = backup.axvisual_anyhost.had_visible_cc
                ? backup.axvisual_anyhost.visible_cc?.decodeBool()
                : nil
            if !writeAXVisualVisibleCC(anyTarget, host: kCFPreferencesAnyHost) {
                failures.append("Could not restore AXVisualSupportAgent anyHost visibility flag.")
            }
        }

        if backup.isControlCenterManaged {
            if let trackedData = readControlCenterTrackedData() {
                if !backup.controlcenter.had_entry {
                    if let updated = ControlCenterAllowlist.removingTrackedEntries(
                        trackedData,
                        bundleIDs: [AllowListPlanner.axVisualSupportAgentBundleID]
                    ) {
                        if !(await writeControlCenterTrackedDataAsync(
                            updated,
                            expectedStates: [AllowListPlanner.axVisualSupportAgentBundleID: nil]
                        )) {
                            failures.append("Could not remove BarX-created AXVisualSupportAgent Control Center entry.")
                        }
                    } else {
                        failures.append("Control Center trackedApplications had an unexpected format.")
                    }
                } else {
                    let restoreAllowed = backup.controlcenter.entry_is_allowed ?? true
                    if let updated = ControlCenterAllowlist.updatingTrackedData(
                        trackedData,
                        bundleID: AllowListPlanner.axVisualSupportAgentBundleID,
                        isAllowed: restoreAllowed
                    ) {
                        if !(await writeControlCenterTrackedDataAsync(
                            updated,
                            expectedStates: [AllowListPlanner.axVisualSupportAgentBundleID: restoreAllowed]
                        )) {
                            failures.append("Could not restore Control Center trackedApplications.")
                        }
                    } else {
                        failures.append("Control Center trackedApplications had an unexpected format.")
                    }
                }
            } else {
                failures.append("Grant Control Center access in Settings -> Indicator to restore the AXVisualSupportAgent icon.")
            }
        }

        guard failures.isEmpty else {
            // Keep the backup intact so the user can retry once access/state is fixed.
            return .failure(ProtectionOverrideError.writeFailed(failures.joined(separator: " ")))
        }

        clearBackup()
        return .success(await statusAsync())
    }

    // MARK: - Scoped File & CFPreferences Access

    private func withOptionalScopedURLAsync<T: Sendable>(for scope: AccessScope, _ body: @MainActor () async -> T) async -> T {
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
        // 1. Security-scoped read: prefer CFPreferences for live cfprefsd state, falling back to file read in the same scope.
        if let scoped: Data = withScopedURL(for: .controlCenter, { url in
            let plistURL = url.hasDirectoryPath
                ? url.appendingPathComponent("group.com.apple.controlcenter.plist")
                : url
            if FileManager.default.isReadableFile(atPath: plistURL.path) {
                let domain = Self.ccDomainPath as CFString
                let key = Self.ccTrackedKey as CFString
                CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                if let raw = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data {
                    return raw
                }
            }
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let tracked = plist[Self.ccTrackedKey] as? Data
            else { return nil }
            return tracked
        }) {
            return scoped
        }

        // 2. Unscoped CFPreferences fallback when no bookmark was usable.
        if FileManager.default.isReadableFile(atPath: Self.ccPlistURL.path) {
            let domain = Self.ccDomainPath as CFString
            let key = Self.ccTrackedKey as CFString
            CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            if let raw = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data {
                return raw
            }
        }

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

    private struct SubprocessResult: Sendable {
        let terminationStatus: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
        let launchError: String?
    }

    nonisolated private static func runSubprocess(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 5.0
    ) -> SubprocessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }

        do {
            try proc.run()
        } catch {
            return SubprocessResult(
                terminationStatus: -1,
                stdout: Data(),
                stderr: Data(),
                timedOut: false,
                launchError: error.localizedDescription
            )
        }

        let capturedOut = OSAllocatedUnfairLock(initialState: Data())
        let capturedErr = OSAllocatedUnfairLock(initialState: Data())
        let drainGroup = DispatchGroup()
        let drainQueue = DispatchQueue.global(qos: .utility)

        drainGroup.enter()
        drainQueue.async {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            capturedOut.withLock { $0 = data }
            drainGroup.leave()
        }

        drainGroup.enter()
        drainQueue.async {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            capturedErr.withLock { $0 = data }
            drainGroup.leave()
        }

        let waitResult = exited.wait(timeout: .now() + timeoutSeconds)
        if waitResult == .timedOut {
            proc.terminate()
            _ = exited.wait(timeout: .now() + 0.2)
            _ = drainGroup.wait(timeout: .now() + 0.2)
            return SubprocessResult(
                terminationStatus: -1,
                stdout: capturedOut.withLock { $0 },
                stderr: capturedErr.withLock { $0 },
                timedOut: true,
                launchError: nil
            )
        }

        _ = drainGroup.wait(timeout: .now() + 1.0)
        return SubprocessResult(
            terminationStatus: proc.terminationStatus,
            stdout: capturedOut.withLock { $0 },
            stderr: capturedErr.withLock { $0 },
            timedOut: false,
            launchError: nil
        )
    }

    nonisolated private static func readPersistedHiddenClientsViaDefaults() -> PersistedClientsReadResult {
        let result = runSubprocess(executablePath: "/usr/bin/defaults", arguments: ["export", uaDomain, "-"])
        if let launchError = result.launchError {
            return .failed("Could not launch defaults: \(launchError)")
        }
        if result.timedOut {
            return .failed("defaults export timed out waiting for cfprefsd")
        }
        guard result.terminationStatus == 0 else {
            let errText = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failed(errText.isEmpty ? "defaults export exited with status \(result.terminationStatus)" : errText)
        }
        guard !result.stdout.isEmpty else {
            return .keyAbsent
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: result.stdout, options: [], format: nil) as? [String: Any] else {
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
        let result = runSubprocess(
            executablePath: "/usr/bin/defaults",
            arguments: ["write", uaDomain, uaHiddenKey, "-array"] + clients
        )
        return result.launchError == nil && !result.timedOut && result.terminationStatus == 0
    }

    @discardableResult
    nonisolated private static func deleteHiddenClientsViaDefaults() -> Bool {
        let result = runSubprocess(
            executablePath: "/usr/bin/defaults",
            arguments: ["delete", uaDomain, uaHiddenKey]
        )
        guard result.launchError == nil, !result.timedOut else {
            return false
        }
        if result.terminationStatus == 0 {
            return true
        }
        let errText = String(data: result.stderr, encoding: .utf8)?.lowercased() ?? ""
        return errText.contains("does not exist")
            || errText.contains("doesn't exist")
            || errText.contains("could not find")
            || errText.contains("cannot find")
            || errText.contains("no such key")
    }

    nonisolated private static func readControlCenterTrackedDataViaDefaults(domainPath: String) -> Data? {
        let result = runSubprocess(
            executablePath: "/usr/bin/defaults",
            arguments: ["export", domainPath, "-"]
        )
        guard result.launchError == nil,
              !result.timedOut,
              result.terminationStatus == 0,
              !result.stdout.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: result.stdout, options: [], format: nil) as? [String: Any],
              let tracked = plist[ccTrackedKey] as? Data
        else {
            return nil
        }
        return tracked
    }

    private func setControlCenterTrackedDataViaCFPreferences(_ data: Data) -> Bool {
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
        return wrote
    }

    nonisolated private static func verifyControlCenterTrackedData(
        _ verified: Data?,
        expectedStates: [String: Bool?]
    ) -> Bool {
        guard let verified,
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
        return true
    }

    /// Synchronous Control Center write + fresh `defaults export` verification.
    /// Intended only for synchronous teardown (`applicationWillTerminate`); interactive callers should use `writeControlCenterTrackedDataAsync`.
    func writeControlCenterTrackedData(_ data: Data, expectedStates: [String: Bool?] = [:]) -> Bool {
        guard setControlCenterTrackedDataViaCFPreferences(data) else {
            return false
        }
        if !expectedStates.isEmpty {
            let verified = Self.readControlCenterTrackedDataViaDefaults(domainPath: Self.ccDomainPath)
            return Self.verifyControlCenterTrackedData(verified, expectedStates: expectedStates)
        }
        return true
    }

    /// Writes Control Center `trackedApplications` and runs cross-process `defaults export` verification off the main actor.
    func writeControlCenterTrackedDataAsync(_ data: Data, expectedStates: [String: Bool?] = [:]) async -> Bool {
        guard setControlCenterTrackedDataViaCFPreferences(data) else {
            return false
        }
        guard !expectedStates.isEmpty else {
            return true
        }
        let domainPath = Self.ccDomainPath
        let verified = await Task.detached(priority: .userInitiated) {
            Self.readControlCenterTrackedDataViaDefaults(domainPath: domainPath)
        }.value
        return Self.verifyControlCenterTrackedData(verified, expectedStates: expectedStates)
    }

    private func readUniversalAccessDictionary() -> [String: Any]? {
        // 1. Security-scoped read: prefer CFPreferences for live cfprefsd state, falling back to file read in the same scope.
        if let scoped: [String: Any] = withScopedURL(for: .universalAccess, { url in
            if FileManager.default.isReadableFile(atPath: url.path) {
                let domain = Self.uaDomain as CFString
                CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                if let display = CFPreferencesCopyValue(Self.uaDisplayKey as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
                    return [Self.uaDisplayKey: display]
                }
            }
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
            else { return nil }
            return plist
        }) {
            return scoped
        }

        // 2. Unscoped CFPreferences fallback when no bookmark was usable.
        if FileManager.default.isReadableFile(atPath: Self.uaPlistURL.path) {
            let domain = Self.uaDomain as CFString
            CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            if let display = CFPreferencesCopyValue(Self.uaDisplayKey as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
                return [Self.uaDisplayKey: display]
            }
        }

        // 3. Direct file read fallback if permitted.
        if let data = try? Data(contentsOf: Self.uaPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            return plist
        }

        return nil
    }

    private func loadBackup() -> IndicatorBackup? {
        if backupStore.exists {
            return backupStore.load()
        }
        // One-time migration from legacy UserDefaults backup to shared ~/.config/hide-ax-indicator/backup.json.
        guard let legacyData = UserDefaults.standard.data(forKey: Self.legacyBackupKey),
              let legacy = try? JSONDecoder().decode(LegacyAppIndicatorBackupRecord.self, from: legacyData)
        else {
            return nil
        }
        let migrated = legacy.toSharedBackup()
        if (try? backupStore.save(migrated)) != nil {
            UserDefaults.standard.removeObject(forKey: Self.legacyBackupKey)
        }
        return migrated
    }

    @discardableResult
    private func saveBackup(_ record: IndicatorBackup) -> Bool {
        do {
            try backupStore.save(record)
            return true
        } catch {
            return false
        }
    }

    private func clearBackup() {
        backupStore.clear()
        UserDefaults.standard.removeObject(forKey: Self.legacyBackupKey)
    }
}
