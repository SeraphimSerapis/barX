import AppKit
import ApplicationServices
import BarXCore
import Observation
import OSLog

/// Unified model of a managed application across running GUI apps, live AX menu bar items, and saved rules.
struct ManagedApp: Identifiable {
    var id: String { bundleID }
    let bundleID: String
    let appName: String
    let detail: String?
    let icon: NSImage?
    let isRunning: Bool
    let isApple: Bool
    let isOwnApp: Bool
    let hasLiveItem: Bool
    let livePID: pid_t?
    let liveKeys: [ItemKey]
    let lastFrame: CGRect?
    let isOffScreenOrNotched: Bool
    let disallowedBySystemSettings: Bool
    let tier: VisibilityTier
}

enum RevealError: LocalizedError {
    case notFound(String)
    case ambiguous(String, matches: [String])
    case notRunning(String)
    case noMenuBarItem(String)
    case cancelled(String)
    case activationFailed(String)

    var errorDescription: String? {
        switch self {
        case let .notFound(target):
            return "No app matching '\(target)' was found."
        case let .ambiguous(target, matches):
            return "Multiple apps match '\(target)': \(matches.joined(separator: ", "))."
        case let .notRunning(name):
            return "\(name) is not currently running."
        case let .noMenuBarItem(name):
            return "\(name) has no accessible menu bar item right now."
        case let .cancelled(name):
            return "Reveal for \(name) was superseded or cancelled."
        case let .activationFailed(name):
            return "Could not activate the menu bar item for \(name)."
        }
    }
}

/// Central coordinator for BarX configuration, allow-list enforcement, reveal/notch click-through,
/// clock-zone Notification Center bypass, auto-rehide, indicator override, and local IPC.
@MainActor
@Observable
final class MenuBarManager {
    private(set) var config: BarXConfig
    private(set) var managedThirdPartyApps: [ManagedApp] = []
    private(set) var disallowedBySystemSettings: Set<String> = []
    private(set) var isTrusted = AXIsProcessTrusted()
    private(set) var hidingBackend: HidingBackend
    private(set) var hasMenuBarAccess = false
    private(set) var isExpanded = true
    private(set) var includeAlwaysHidden = false
    private(set) var isFloatingBarVisible = false
    private(set) var clockZoneActive = false
    private(set) var statusMessage: String?
    private(set) var ipcServerActive = false
    private(set) var ipcSocketPath: String = IPCTransport.defaultSocketPath
    private(set) var protectionStatus: ProtectionOverrideStatus
    private(set) var toggleHotKeyRegistered = false
    private(set) var searchHotKeyRegistered = false

    let canHide = MenuBarAllowList.isAvailable
    let protectionService = ProtectionOverrideService()

    var needsMenuBarAccess: Bool {
        hidingBackend == .controlCenter && !hasMenuBarAccess
    }

    var effectiveCanHide: Bool {
        hidingBackend != .unavailable
    }

    var onRequestToggleFloatingBar: (@MainActor (_ focusSearch: Bool) -> Void)?
    var onNeedsIndicatorAccess: (@MainActor () -> Void)?
    var isPointerInsideFloatingBar: (@MainActor () -> Bool)?

    var visibleApps: [ManagedApp] {
        managedThirdPartyApps.filter { $0.tier == .visible && !$0.disallowedBySystemSettings }
    }

    var hiddenApps: [ManagedApp] {
        managedThirdPartyApps.filter { $0.tier == .hidden && $0.isRunning }
    }

    var alwaysHiddenApps: [ManagedApp] {
        managedThirdPartyApps.filter { $0.tier == .alwaysHidden && $0.isRunning }
    }

    var assertionActive: Bool {
        token?.isValid == true || !managedHiddenBundles.isEmpty
    }

    var appBuildVersion: String {
        BarXVersion.bundleDisplayVersion(infoDictionary: Bundle.main.infoDictionary)
    }

    @ObservationIgnored private var knownApps: [String: ManagedApp] = [:]
    @ObservationIgnored private let configStore: BarXConfigStore
    @ObservationIgnored private let managedHiddenStore: ManagedHiddenLedgerStore
    @ObservationIgnored private var managedHiddenBundles: Set<String> = []
    @ObservationIgnored private var ledgerCorruptionError: String?
    @ObservationIgnored private let controlCenterApplyCoalescer = SerialAsyncCoalescer<String?>()
    @ObservationIgnored private var liveItemsByBundle: [String: [ScannedMenuBarItem]] = [:]
    @ObservationIgnored private var token: MenuBarAllowList.Token?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var revealGeneration = 0
    @ObservationIgnored private var revealTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var launchScanTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var clockExitTask: Task<Void, Never>?
    @ObservationIgnored private var autoRehideTask: Task<Void, Never>?
    @ObservationIgnored private var trustPollTask: Task<Void, Never>?
    @ObservationIgnored private var clockZoneMonitor: ClockZoneMonitor?
    @ObservationIgnored private var globalHotKey: GlobalHotKey?
    @ObservationIgnored private var ipcServer: LocalIPCServer?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var appObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var clickThroughBundleID: String?
    @ObservationIgnored private var clickThroughExclusive = false

    private let log = Logger(subsystem: "dev.messerschmidt.barx", category: "MenuBar")

    init(
        configStore: BarXConfigStore = BarXConfigStore(),
        managedHiddenStore: ManagedHiddenLedgerStore = ManagedHiddenLedgerStore()
    ) {
        self.configStore = configStore
        self.managedHiddenStore = managedHiddenStore
        self.config = configStore.load()
        let isMacOS27_4OrNewer = ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 0)
        )
        if isMacOS27_4OrNewer {
            self.hidingBackend = .controlCenter
        } else if MenuBarAllowList.isAvailable {
            self.hidingBackend = .assessmentMode
        } else {
            self.hidingBackend = .unavailable
        }
        self.hasMenuBarAccess = protectionService.hasControlCenterAccess
        self.protectionStatus = protectionService.initialPlaceholderStatus()
    }

    // MARK: - Lifecycle

    func start() async {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        switch managedHiddenStore.loadChecked() {
        case .missing:
            managedHiddenBundles = []
            ledgerCorruptionError = nil
        case let .loaded(ids):
            managedHiddenBundles = ids
            ledgerCorruptionError = nil
        case let .corrupt(reason):
            managedHiddenBundles = []
            let message = "Recovery ledger at \(managedHiddenStore.url.path) is corrupt (\(reason)). Preserving file and refusing to modify Menu Bar preferences until inspected or removed."
            ledgerCorruptionError = message
            statusMessage = message
        }
        hasMenuBarAccess = protectionService.hasControlCenterAccess
        observeSystemEvents()
        setupHotKeys()
        setupClockZoneMonitor()
        syncIPCServer()

        // Crash recovery: restore any leftover BarX-hidden Control Center entries before applying fresh state.
        if hidingBackend == .controlCenter && ledgerCorruptionError == nil && !managedHiddenBundles.isEmpty {
            if hasMenuBarAccess {
                restoreAllManagedHiddenSync()
            } else {
                statusMessage = "\(managedHiddenBundles.count) icon(s) hidden in a previous session are waiting for Control Center access to restore. Click Allow Menu Bar Access... or run 'barx restore-menubar'."
            }
        }

        if config.hideProtectionIndicator {
            switch await protectionService.hideAsync() {
            case let .success(updated):
                protectionStatus = updated
            case let .failure(error):
                _ = mutateConfig { $0.hideProtectionIndicator = false }
                statusMessage = error.localizedDescription
                protectionStatus = await protectionService.statusAsync()
            }
        } else {
            protectionStatus = await protectionService.statusAsync()
        }

        if !isTrusted {
            requestAccessibility()
            trustPollTask = Task { [weak self] in
                let startedAt = ContinuousClock.now
                while !Task.isCancelled {
                    let interval: Duration = (ContinuousClock.now - startedAt) < .seconds(30) ? .seconds(1) : .seconds(5)
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled, let self else { return }
                    if AXIsProcessTrusted() {
                        self.trustPollTask = nil
                        self.isTrusted = true
                        await self.rescan()
                        await self.collapse(rescanIfNeeded: false)
                        return
                    }
                }
            }
        } else {
            await rescan()
            await collapse(rescanIfNeeded: false)
        }
    }

    func shutdown() {
        trustPollTask?.cancel()
        trustPollTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        for task in launchScanTasks.values {
            task.cancel()
        }
        launchScanTasks.removeAll()
        revealTask?.cancel()
        revealTask = nil
        clockExitTask?.cancel()
        clockExitTask = nil
        autoRehideTask?.cancel()
        autoRehideTask = nil

        clockZoneMonitor?.stop()
        clockZoneMonitor = nil
        globalHotKey?.stop()
        globalHotKey = nil
        ipcServer?.stop()
        ipcServer = nil
        ipcServerActive = false

        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        let nc = NotificationCenter.default
        for observer in appObservers {
            nc.removeObserver(observer)
        }
        appObservers.removeAll()

        releaseAssertion()
        if !managedHiddenBundles.isEmpty {
            restoreAllManagedHiddenSync()
        }
        isExpanded = true
        includeAlwaysHidden = false
        clockZoneActive = false
    }

    // MARK: - Accessibility & Permissions

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        isTrusted = AXIsProcessTrustedWithOptions(options)
    }

    /// Triggers the system Accessibility prompt (registers BarX in macOS Settings if absent)
    /// and opens the System Settings pane directly, since macOS 27 suppresses repeat prompts.
    func openAccessibilitySettings() {
        requestAccessibility()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @discardableResult
    func requestMenuBarAccess() -> Bool {
        _ = protectionService.requestAccess(for: .controlCenter)
        hasMenuBarAccess = protectionService.hasControlCenterAccess
        refreshProtectionStatus()
        if hasMenuBarAccess {
            if !managedHiddenBundles.isEmpty {
                restoreAllManagedHiddenSync()
            }
            statusMessage = nil
            Task {
                await rescan()
                await collapse(rescanIfNeeded: false)
            }
        }
        return hasMenuBarAccess
    }

    private func refreshTrustState() {
        let nowTrusted = AXIsProcessTrusted()
        let becameTrusted = !isTrusted && nowTrusted
        let hadMenuBarAccess = hasMenuBarAccess
        isTrusted = nowTrusted
        hasMenuBarAccess = protectionService.hasControlCenterAccess
        let becameMenuBarAccessible = !hadMenuBarAccess && hasMenuBarAccess
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.protectionStatus = await self.protectionService.statusAsync()
        }
        if becameMenuBarAccessible && !managedHiddenBundles.isEmpty {
            restoreAllManagedHiddenSync()
        }
        if becameTrusted || becameMenuBarAccessible {
            trustPollTask?.cancel()
            trustPollTask = nil
            Task {
                await rescan()
                await collapse(rescanIfNeeded: false)
            }
        }
    }

    func refreshProtectionStatus() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.protectionStatus = await self.protectionService.statusAsync()
        }
    }

    func openFullDiskAccessSettings() {
        protectionService.openFullDiskAccessSettings()
    }

    private struct OperationError {
        let code: String
        let message: String
    }

    func setProtectionIndicatorHidden(_ hidden: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.applyProtectionIndicatorChange(hidden: hidden, navigateOnDenied: true)
        }
    }

    @discardableResult
    func restoreProtectionIndicator() async -> Result<ProtectionOverrideStatus, Error> {
        let result = await protectionService.restoreAsync()
        switch result {
        case let .success(updated):
            protectionStatus = updated
            if let saveErr = mutateConfig({ $0.hideProtectionIndicator = false }) {
                return .failure(ProtectionOverrideError.writeFailed(saveErr))
            }
            statusMessage = nil
            if !isExpanded || !includeAlwaysHidden {
                _ = await applyAllowList()
            }
        case let .failure(error):
            statusMessage = error.localizedDescription
            protectionStatus = await protectionService.statusAsync()
        }
        return result
    }

    private func applyProtectionIndicatorChange(hidden: Bool, navigateOnDenied: Bool) async -> OperationError? {
        if hidden {
            switch await protectionService.hideAsync() {
            case let .success(updated):
                protectionStatus = updated
                if let saveErr = mutateConfig({ $0.hideProtectionIndicator = true }) {
                    return OperationError(code: "persist_failed", message: saveErr)
                }
                statusMessage = nil
                if !isExpanded || !includeAlwaysHidden {
                    if let applyErr = await applyAllowList() {
                        return OperationError(code: "apply_failed", message: applyErr)
                    }
                }
                return nil
            case let .failure(error):
                if config.hideProtectionIndicator {
                    _ = mutateConfig { $0.hideProtectionIndicator = false }
                }
                statusMessage = error.localizedDescription
                protectionStatus = await protectionService.statusAsync()
                if navigateOnDenied, case ProtectionOverrideError.universalAccessWriteDenied = error {
                    onNeedsIndicatorAccess?()
                }
                return OperationError(code: "indicator_failed", message: error.localizedDescription)
            }
        } else {
            switch await protectionService.restoreAsync() {
            case let .success(updated):
                protectionStatus = updated
                if let saveErr = mutateConfig({ $0.hideProtectionIndicator = false }) {
                    return OperationError(code: "persist_failed", message: saveErr)
                }
                statusMessage = nil
                if !isExpanded || !includeAlwaysHidden {
                    if let applyErr = await applyAllowList() {
                        return OperationError(code: "apply_failed", message: applyErr)
                    }
                }
                return nil
            case let .failure(error):
                statusMessage = error.localizedDescription
                protectionStatus = await protectionService.statusAsync()
                return OperationError(code: "indicator_failed", message: error.localizedDescription)
            }
        }
    }

    func toggleProtectionIndicator() {
        setProtectionIndicatorHidden(!config.hideProtectionIndicator)
    }

    // MARK: - Config Mutations

    func updateConfig(_ mutate: (inout BarXConfig) -> Void) {
        let previous = config
        guard mutateConfig(mutate) == nil else { return }

        if config.clockZoneFixEnabled != previous.clockZoneFixEnabled {
            setupClockZoneMonitor()
        } else if config.clockZoneWidth != previous.clockZoneWidth {
            clockZoneMonitor?.updateConfiguredWidth(config.clockZoneWidth)
        }

        if config.toggleHotKey != previous.toggleHotKey || config.searchHotKey != previous.searchHotKey {
            globalHotKey?.update(toggle: config.toggleHotKey, search: config.searchHotKey)
            syncHotKeyRegistrationFlags()
        }

        if config.ipcEnabled != previous.ipcEnabled {
            syncIPCServer()
        }

        let indicatorChanged = config.hideProtectionIndicator != previous.hideProtectionIndicator
        if indicatorChanged {
            let target = config.hideProtectionIndicator
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.applyProtectionIndicatorChange(hidden: target, navigateOnDenied: true)
            }
        }

        rebuildKnownApps()
        let visibilityChanged = config.appRules != previous.appRules
            || config.defaultVisibility != previous.defaultVisibility
            || config.hiddenSystemItems != previous.hiddenSystemItems
        if visibilityChanged && !indicatorChanged && (!isExpanded || !includeAlwaysHidden) {
            Task { _ = await applyAllowList() }
        }
    }

    func setVisibility(bundleID: String, tier: VisibilityTier) {
        guard !bundleID.isEmpty else { return }
        guard mutateConfig({ $0.appRules[bundleID] = tier }) == nil else { return }
        statusMessage = nil
        rebuildKnownApps()
        if !isExpanded || !includeAlwaysHidden {
            Task { _ = await applyAllowList() }
        }
    }

    func setSystemItemHidden(_ item: SystemItemID, hidden: Bool) {
        guard hidingBackend == .assessmentMode else {
            statusMessage = "Hiding system items is only supported on the macOS 27.0-27.3 assessment-mode backend."
            return
        }
        guard mutateConfig({
            if hidden {
                $0.hiddenSystemItems.insert(item.rawValue)
            } else {
                $0.hiddenSystemItems.remove(item.rawValue)
            }
        }) == nil else { return }
        statusMessage = nil
        if !isExpanded || !includeAlwaysHidden {
            Task { _ = await applyAllowList() }
        }
    }

    func setFloatingBarVisibility(visible: Bool) {
        isFloatingBarVisible = visible
        if visible {
            autoRehideTask?.cancel()
            autoRehideTask = nil
        } else {
            scheduleAutoRehideIfNeeded()
        }
    }

    // MARK: - Expand / Collapse / Toggle

    @discardableResult
    func toggle(includeAlwaysHidden: Bool = false) async -> String? {
        if isExpanded {
            if includeAlwaysHidden && !self.includeAlwaysHidden {
                return await expand(includeAlwaysHidden: true)
            } else {
                return await collapse()
            }
        } else {
            return await expand(includeAlwaysHidden: includeAlwaysHidden)
        }
    }

    @discardableResult
    func expand(includeAlwaysHidden: Bool = false) async -> String? {
        revealGeneration += 1
        revealTask?.cancel()
        revealTask = nil
        clickThroughBundleID = nil
        clickThroughExclusive = false
        isExpanded = true
        self.includeAlwaysHidden = includeAlwaysHidden

        let applyErr: String?
        if hidingBackend == .controlCenter {
            applyErr = await applyAllowList()
        } else if includeAlwaysHidden || (!AllowListPlanner.hasAnyAlwaysHiddenPolicy(config: config) && config.hiddenSystemItems.isEmpty) {
            releaseAssertion()
            statusMessage = nil
            applyErr = nil
        } else {
            applyErr = await applyAllowList()
        }
        scheduleAutoRehideIfNeeded()
        return applyErr
    }

    @discardableResult
    func collapse(rescanIfNeeded: Bool = true) async -> String? {
        autoRehideTask?.cancel()
        autoRehideTask = nil
        revealGeneration += 1
        revealTask?.cancel()
        revealTask = nil
        clickThroughBundleID = nil
        clickThroughExclusive = false

        guard effectiveCanHide && (hidingBackend == .controlCenter || isTrusted) else {
            isExpanded = true
            includeAlwaysHidden = false
            rebuildKnownApps()
            return nil
        }

        isExpanded = false
        includeAlwaysHidden = false

        if rescanIfNeeded {
            if hidingBackend == .controlCenter {
                await rescan(includeAXInventory: false, syncProtectionIndicator: false)
            } else if token == nil {
                await rescan(includeAXInventory: true, syncProtectionIndicator: false)
            }
        }
        return await applyAllowList()
    }

    // MARK: - Scanning & State Merge

    func rescan(includeAXInventory: Bool = true, syncProtectionIndicator: Bool = true) async {
        isTrusted = AXIsProcessTrusted()
        if let trackedData = protectionService.readControlCenterTrackedData(),
           let disallowed = ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: trackedData) {
            hasMenuBarAccess = protectionService.isControlCenterPlistWritable
            disallowedBySystemSettings = disallowed.subtracting(managedHiddenBundles)
        } else {
            hasMenuBarAccess = false
            disallowedBySystemSettings = MenuBarInventory.readDisallowedBundleIDs().subtracting(managedHiddenBundles)
        }

        if includeAXInventory && isTrusted {
            let scanned = await MenuBarInventory.scan()
            liveItemsByBundle = Dictionary(grouping: scanned, by: \.bundleID)
        } else {
            let runningIDs = Set(
                NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
            )
            liveItemsByBundle = liveItemsByBundle.filter { runningIDs.contains($0.key) }
        }
        if syncProtectionIndicator && config.hideProtectionIndicator {
            let currentProtection = await protectionService.statusAsync()
            let hasUnhiddenClient = currentProtection.activeClients.contains { client in
                currentProtection.liveActivityHiddenByClient[client.id] != true
            }
            if hasUnhiddenClient {
                switch await protectionService.hideAsync() {
                case let .success(updated):
                    protectionStatus = updated
                case let .failure(error):
                    protectionStatus = await protectionService.statusAsync()
                    if case ProtectionOverrideError.universalAccessWriteDenied = error {
                        _ = mutateConfig { $0.hideProtectionIndicator = false }
                        statusMessage = error.localizedDescription
                    }
                }
            } else {
                protectionStatus = currentProtection
            }
        }
        rebuildKnownApps()
    }

    private static func isEmbeddedHelper(_ app: NSRunningApplication) -> Bool {
        app.bundleURL?.path.contains(".app/Contents/") == true
    }

    private func rebuildKnownApps() {
        let running = NSWorkspace.shared.runningApplications.filter(MenuBarInventory.isGUIApp)
        var runningByBundle: [String: NSRunningApplication] = [:]
        for app in running {
            guard let id = app.bundleIdentifier, !id.isEmpty else { continue }
            let hasLive = !(liveItemsByBundle[id]?.isEmpty ?? true)
            let hasRule = config.appRules[id] != nil
            if Self.isEmbeddedHelper(app) && !hasLive && !hasRule {
                continue
            }
            if runningByBundle[id] == nil {
                runningByBundle[id] = app
            }
        }

        let ownBundleID = Bundle.main.bundleIdentifier
        var allBundleIDs = Set(runningByBundle.keys)
        allBundleIDs.formUnion(liveItemsByBundle.keys)
        allBundleIDs.formUnion(config.appRules.keys)

        let existing = knownApps
        let screenSnapshot = liveItemsByBundle.isEmpty ? nil : MenuBarInventory.screenSnapshot()
        var merged: [String: ManagedApp] = [:]

        for bundleID in allBundleIDs {
            let runningApp = runningByBundle[bundleID]
            let liveItems = liveItemsByBundle[bundleID] ?? []
            let prev = existing[bundleID]
            let isApple = MenuBarInventory.isApple(bundleID)
            let isOwnApp = bundleID == ownBundleID
            let isRunning = runningApp != nil || !liveItems.isEmpty
            let appName = runningApp?.localizedName
                ?? liveItems.first?.appName
                ?? prev?.appName
                ?? bundleID.split(separator: ".").last.map(String.init)
                ?? bundleID

            let firstLive = liveItems.first
            let detail = firstLive?.title.flatMap { $0 == appName ? nil : $0 } ?? prev?.detail
            let icon: NSImage?
            if isApple || isOwnApp {
                icon = nil
            } else {
                icon = prev?.icon ?? runningApp?.icon ?? Self.iconForBundleID(bundleID)
            }
            let lastFrame = firstLive?.frame ?? prev?.lastFrame
            let offScreen: Bool
            if let frame = firstLive?.frame, let screenSnapshot {
                let (bounds, notchRect) = screenSnapshot.boundsAndNotch(for: CGPoint(x: frame.midX, y: frame.midY))
                offScreen = Layout.isLikelyOffScreenOrNotched(frame, menuBarBounds: bounds, notchRect: notchRect)
            } else {
                offScreen = false
            }

            let tier: VisibilityTier
            if isOwnApp {
                tier = .visible
            } else {
                tier = config.appRules[bundleID] ?? config.defaultVisibility
            }

            merged[bundleID] = ManagedApp(
                bundleID: bundleID,
                appName: appName,
                detail: detail,
                icon: icon,
                isRunning: isRunning,
                isApple: isApple,
                isOwnApp: isOwnApp,
                hasLiveItem: !liveItems.isEmpty,
                livePID: firstLive?.pid ?? runningApp?.processIdentifier,
                liveKeys: liveItems.map(\.key),
                lastFrame: lastFrame,
                isOffScreenOrNotched: offScreen,
                disallowedBySystemSettings: disallowedBySystemSettings.contains(bundleID),
                tier: tier
            )
        }

        knownApps = merged
        managedThirdPartyApps = merged.values
            .filter { !$0.isApple && !$0.isOwnApp }
            .sorted { lhs, rhs in
                if lhs.isRunning != rhs.isRunning { return lhs.isRunning && !rhs.isRunning }
                let cmp = lhs.appName.localizedCaseInsensitiveCompare(rhs.appName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.bundleID < rhs.bundleID
            }
    }

    // MARK: - Reveal with Notch Click-Through

    func reveal(bundleID: String) async {
        _ = await reveal(bundleID)
    }

    @discardableResult
    func reveal(_ target: String) async -> Result<String, RevealError> {
        let resolved: ManagedApp
        switch resolveTarget(target) {
        case let .success(app):
            resolved = app
        case let .failure(error):
            statusMessage = error.localizedDescription
            return .failure(error)
        }

        guard resolved.isRunning, let pid = resolved.livePID else {
            let err = RevealError.notRunning(resolved.appName)
            statusMessage = err.localizedDescription
            return .failure(err)
        }

        revealGeneration += 1
        let activeRevealGen = revealGeneration
        revealTask?.cancel()
        revealTask = nil
        statusMessage = nil

        let wasRestricted = !isExpanded || assertionActive
        let baselineOverlays = OpenMenuWatcher.overlayWindowIDs(of: pid)

        // Step 1: Temporarily allow the target in the active hiding backend.
        if wasRestricted && effectiveCanHide {
            clickThroughBundleID = resolved.bundleID
            clickThroughExclusive = false
            await applyAllowList()
            guard !Task.isCancelled, activeRevealGen == revealGeneration else {
                return .failure(.cancelled(resolved.appName))
            }
        }

        // Step 2: Poll for a fresh on-screen drawn frame. Engage exclusive click-through only on assessmentMode.
        var targetItem: ScannedMenuBarItem?
        let pollStart = ContinuousClock.now
        let pollTimeout: Duration = hidingBackend == .controlCenter ? .milliseconds(2000) : .milliseconds(1500)
        var usedExclusive = false

        while !Task.isCancelled && activeRevealGen == revealGeneration {
            let scanned = await MenuBarInventory.scan(pid: pid, bundleID: resolved.bundleID, appName: resolved.appName)
            guard !Task.isCancelled, activeRevealGen == revealGeneration else {
                return .failure(.cancelled(resolved.appName))
            }
            if let onScreen = scanned.first(where: { item in
                let (bounds, notchRect) = MenuBarInventory.menuBarBoundsAndNotch(for: CGPoint(x: item.frame.midX, y: item.frame.midY))
                return !Layout.isLikelyOffScreenOrNotched(item.frame, menuBarBounds: bounds, notchRect: notchRect)
            }) {
                targetItem = onScreen
                break
            } else if let first = scanned.first {
                targetItem = first
            }

            let elapsed = ContinuousClock.now - pollStart
            if hidingBackend == .assessmentMode && elapsed >= .milliseconds(600) && !usedExclusive && wasRestricted && effectiveCanHide {
                usedExclusive = true
                clickThroughExclusive = true
                await applyAllowList()
                guard !Task.isCancelled, activeRevealGen == revealGeneration else {
                    return .failure(.cancelled(resolved.appName))
                }
            }
            // On Control Center backend there is no exclusive click-through mode; once a live item is
            // present and has had a short relayout window, fall through to AXPress instead of waiting 2s.
            if hidingBackend == .controlCenter && targetItem != nil && elapsed >= .milliseconds(500) {
                break
            }
            if elapsed >= pollTimeout {
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        guard !Task.isCancelled, activeRevealGen == revealGeneration else {
            return .failure(.cancelled(resolved.appName))
        }

        // Never use stale cached coordinates if the app exited or has no live item.
        guard let item = targetItem, let runningApp = NSRunningApplication(processIdentifier: pid), !runningApp.isTerminated else {
            clickThroughBundleID = nil
            clickThroughExclusive = false
            if wasRestricted && effectiveCanHide {
                await applyAllowList()
            }
            let err = RevealError.noMenuBarItem(resolved.appName)
            statusMessage = err.localizedDescription
            return .failure(err)
        }

        // Step 3: Press via AX off the main thread.
        let pressed = await MenuBarInventory.press(pid: pid, key: item.key)
        guard !Task.isCancelled, activeRevealGen == revealGeneration else {
            return .failure(.cancelled(resolved.appName))
        }

        // Step 4: Last resort synthetic click ONLY on a fresh, valid, on-screen frame.
        var activated = pressed
        if !pressed {
            let (bounds, notchRect) = MenuBarInventory.menuBarBoundsAndNotch(for: CGPoint(x: item.frame.midX, y: item.frame.midY))
            if !Layout.isLikelyOffScreenOrNotched(item.frame, menuBarBounds: bounds, notchRect: notchRect) {
                activated = await PointerEvents.click(at: CGPoint(x: item.frame.midX, y: item.frame.midY))
                guard !Task.isCancelled, activeRevealGen == revealGeneration else {
                    return .failure(.cancelled(resolved.appName))
                }
            }
        }

        guard activated else {
            clickThroughBundleID = nil
            clickThroughExclusive = false
            if wasRestricted && effectiveCanHide {
                await applyAllowList()
            }
            let err = RevealError.activationFailed(resolved.appName)
            statusMessage = err.localizedDescription
            return .failure(err)
        }

        // Step 5: Watch for menu close, then restore the normal hiding state.
        if wasRestricted && effectiveCanHide {
            revealTask = Task { [weak self] in
                await OpenMenuWatcher.waitUntilClosed(pid: pid, ignoring: baselineOverlays)
                guard !Task.isCancelled, let self, self.revealGeneration == activeRevealGen else { return }
                self.revealTask = nil
                self.clickThroughBundleID = nil
                self.clickThroughExclusive = false
                await self.applyAllowList()
            }
        } else {
            clickThroughBundleID = nil
            clickThroughExclusive = false
        }

        return .success(resolved.bundleID)
    }

    private static func isBundleIDLike(_ value: String) -> Bool {
        guard !value.contains(where: \.isWhitespace) else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty }
    }

    func resolveTarget(_ query: String) -> Result<ManagedApp, RevealError> {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return .failure(.notFound(query)) }
        let lowered = needle.lowercased()

        let candidates = managedThirdPartyApps
        if let exactBundle = candidates.first(where: { $0.bundleID.lowercased() == lowered }) {
            return .success(exactBundle)
        }
        let exactNameMatches = candidates.filter { $0.appName.lowercased() == lowered }
        if exactNameMatches.count == 1, let match = exactNameMatches.first {
            return .success(match)
        }
        if exactNameMatches.count > 1 {
            return .failure(.ambiguous(query, matches: exactNameMatches.map(\.bundleID)))
        }
        // Do not fuzzily reroute dotted bundle IDs onto unrelated running apps.
        if Self.isBundleIDLike(needle) {
            return .failure(.notFound(query))
        }
        let substringMatches = candidates.filter {
            $0.appName.lowercased().contains(lowered) || $0.bundleID.lowercased().contains(lowered)
        }
        if substringMatches.count == 1, let match = substringMatches.first {
            return .success(match)
        }
        if substringMatches.count > 1 {
            return .failure(.ambiguous(query, matches: substringMatches.map(\.appName)))
        }
        return .failure(.notFound(query))
    }

    // MARK: - Allow-List Enforcement

    private func releaseAssertion() {
        generation += 1
        let old = token
        token = nil
        old?.invalidate()
    }

    @discardableResult
    private func applyAllowList() async -> String? {
        switch hidingBackend {
        case .unavailable:
            return nil
        case .controlCenter:
            return await applyControlCenterVisibility()
        case .assessmentMode:
            break
        }

        let descriptors = buildRunningAppDescriptors()
        let presentation = BarPresentationState(
            isExpanded: isExpanded,
            includeAlwaysHidden: includeAlwaysHidden,
            clockZoneActive: clockZoneActive,
            clickThroughBundleID: clickThroughBundleID,
            clickThroughExclusive: clickThroughExclusive
        )
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: descriptors,
            presentation: presentation,
            disallowedBySystemSettings: disallowedBySystemSettings
        )

        if !plan.shouldAssertRestriction {
            releaseAssertion()
            statusMessage = nil
            return nil
        }

        generation += 1
        let currentGen = generation

        do {
            let newToken = try await MenuBarAllowList.activate(
                allowing: plan.allowedBundleIDs,
                systemItems: plan.allowedSystemItems
            )
            guard currentGen == generation else {
                newToken.invalidate()
                return nil
            }
            let old = token
            token = newToken
            old?.invalidate()
            statusMessage = nil
            return nil
        } catch {
            // Generation guard prevents a stale failed activation from clobbering a newer valid state.
            guard currentGen == generation else { return nil }
            let message = error.localizedDescription
            log.error("Allow-list activation failed: \(message, privacy: .public)")
            releaseAssertion()
            if message.contains("VisibilityRestrictionError") || message.contains("missing entitlement") {
                log.notice("Falling back to Control Center hiding backend after assessment-mode rejection.")
                hidingBackend = .controlCenter
                hasMenuBarAccess = protectionService.hasControlCenterAccess
                setupClockZoneMonitor()
                return await applyControlCenterVisibility()
            }
            isExpanded = true
            includeAlwaysHidden = false
            let failure = "Could not hide icons: \(message)"
            statusMessage = failure
            return failure
        }
    }

    private func desiredControlCenterHiddenBundles() -> Set<String> {
        let ownBundleID = Bundle.main.bundleIdentifier
        var hidden = Set<String>()
        for app in managedThirdPartyApps {
            guard app.bundleID != ownBundleID else { continue }
            if app.bundleID == clickThroughBundleID { continue }
            let hasExplicitRule = config.appRules[app.bundleID] != nil
            let isAlreadyManaged = managedHiddenBundles.contains(app.bundleID)
            let eligible = hasExplicitRule
                ? (app.isRunning || app.hasLiveItem || isAlreadyManaged)
                : (app.hasLiveItem || isAlreadyManaged)
            guard eligible else { continue }
            if isExpanded {
                if !includeAlwaysHidden && app.tier == .alwaysHidden {
                    hidden.insert(app.bundleID)
                }
            } else if app.tier == .hidden || app.tier == .alwaysHidden {
                hidden.insert(app.bundleID)
            }
        }
        return hidden
    }

    @discardableResult
    private func applyControlCenterVisibility() async -> String? {
        await controlCenterApplyCoalescer.run { [weak self] in
            guard let self else { return nil }
            return await self.applyControlCenterVisibilityOnce()
        }
    }

    @discardableResult
    private func applyControlCenterVisibilityOnce() async -> String? {
        if let ledgerError = ledgerCorruptionError {
            statusMessage = ledgerError
            return ledgerError
        }
        guard let trackedData = protectionService.readControlCenterTrackedData() else {
            hasMenuBarAccess = false
            isExpanded = true
            includeAlwaysHidden = false
            let message = "Menu Bar preferences access is required on macOS 27.4 to hide icons. Click Allow Menu Bar Access... to grant it."
            statusMessage = message
            return message
        }
        guard let currentDisallowed = ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: trackedData) else {
            let message = "Control Center trackedApplications plist has an unexpected format; refusing to modify it."
            statusMessage = message
            return message
        }

        let desiredHidden = desiredControlCenterHiddenBundles()
        let (updates, nextManaged) = AllowListPlanner.controlCenterUpdates(
            desiredHidden: desiredHidden,
            previouslyManagedHidden: managedHiddenBundles,
            currentTrackedDisallowed: currentDisallowed
        )

        if updates.isEmpty {
            let managedChanged = managedHiddenBundles != nextManaged
            if managedChanged {
                managedHiddenBundles = nextManaged
                if nextManaged.isEmpty {
                    managedHiddenStore.clear()
                } else {
                    try? managedHiddenStore.save(nextManaged)
                }
            }
            if !hasMenuBarAccess {
                hasMenuBarAccess = true
            }
            if statusMessage != nil {
                statusMessage = nil
            }
            let nextDisallowed = currentDisallowed.subtracting(managedHiddenBundles)
            let disallowedChanged = disallowedBySystemSettings != nextDisallowed
            if disallowedChanged {
                disallowedBySystemSettings = nextDisallowed
            }
            if managedChanged || disallowedChanged {
                rebuildKnownApps()
            }
            return nil
        }

        // Persist the UNION of previous and proposed managed sets BEFORE modifying Control Center.
        // Abort if the ledger cannot be persisted so no restriction can ever become unrecoverable.
        let inflight = managedHiddenBundles.union(nextManaged)
        if inflight != managedHiddenBundles || !FileManager.default.fileExists(atPath: managedHiddenStore.url.path) {
            do {
                try managedHiddenStore.save(inflight)
            } catch {
                let message = "Could not persist recovery ledger: \(error.localizedDescription). Refusing to modify Menu Bar preferences."
                statusMessage = message
                return message
            }
        }

        guard let updatedData = ControlCenterAllowlist.updatingTrackedData(trackedData, updates: updates) else {
            managedHiddenBundles = inflight
            let message = "Control Center trackedApplications plist could not be serialized; refusing to modify it."
            statusMessage = message
            return message
        }

        let expectedStates = updates.mapValues { Optional($0) }
        guard await protectionService.writeControlCenterTrackedDataAsync(updatedData, expectedStates: expectedStates) else {
            managedHiddenBundles = inflight
            hasMenuBarAccess = protectionService.hasControlCenterAccess
            let message = "Could not verify write to Control Center Menu Bar preferences. Click Allow Menu Bar Access... to check permissions."
            statusMessage = message
            return message
        }

        managedHiddenBundles = nextManaged
        if nextManaged.isEmpty {
            managedHiddenStore.clear()
        } else if nextManaged != inflight {
            try? managedHiddenStore.save(nextManaged)
        }
        if !hasMenuBarAccess {
            hasMenuBarAccess = true
        }
        if statusMessage != nil {
            statusMessage = nil
        }
        let refreshedDisallowed = ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: updatedData) ?? currentDisallowed
        let nextDisallowed = refreshedDisallowed.subtracting(managedHiddenBundles)
        if disallowedBySystemSettings != nextDisallowed {
            disallowedBySystemSettings = nextDisallowed
        }
        rebuildKnownApps()
        return nil
    }

    private func restoreAllManagedHiddenSync() {
        guard ledgerCorruptionError == nil else {
            return
        }
        guard !managedHiddenBundles.isEmpty else {
            managedHiddenStore.clear()
            return
        }
        guard let trackedData = protectionService.readControlCenterTrackedData(),
              let currentDisallowed = ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: trackedData)
        else {
            return
        }
        let (updates, nextManaged) = AllowListPlanner.controlCenterUpdates(
            desiredHidden: [],
            previouslyManagedHidden: managedHiddenBundles,
            currentTrackedDisallowed: currentDisallowed
        )
        if updates.isEmpty {
            managedHiddenBundles = nextManaged
            managedHiddenStore.clear()
            return
        }
        guard let updatedData = ControlCenterAllowlist.updatingTrackedData(trackedData, updates: updates) else {
            log.error("Failed to serialize Control Center trackedApplications during recovery; keeping ledger.")
            return
        }
        let expectedStates = updates.mapValues { Optional($0) }
        if protectionService.writeControlCenterTrackedData(updatedData, expectedStates: expectedStates) {
            managedHiddenBundles = nextManaged
            managedHiddenStore.clear()
            disallowedBySystemSettings = (ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: updatedData) ?? currentDisallowed)
                .subtracting(managedHiddenBundles)
        }
    }

    private func buildRunningAppDescriptors() -> [RunningAppDescriptor] {
        let ownBundleID = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var descriptors: [RunningAppDescriptor] = []

        for app in NSWorkspace.shared.runningApplications {
            guard MenuBarInventory.isGUIApp(app),
                  let bundleID = app.bundleIdentifier,
                  !bundleID.isEmpty,
                  seen.insert(bundleID).inserted
            else { continue }

            descriptors.append(
                RunningAppDescriptor(
                    bundleID: bundleID,
                    isApple: MenuBarInventory.isApple(bundleID),
                    isGUIApp: true,
                    isOwnApp: bundleID == ownBundleID
                )
            )
        }

        // Preserve any app with a live AX item even if NSWorkspace briefly missed it.
        for bundleID in liveItemsByBundle.keys where seen.insert(bundleID).inserted {
            descriptors.append(
                RunningAppDescriptor(
                    bundleID: bundleID,
                    isApple: MenuBarInventory.isApple(bundleID),
                    isGUIApp: true,
                    isOwnApp: bundleID == ownBundleID
                )
            )
        }

        return descriptors
    }

    // MARK: - Clock Zone & Auto-Rehide

    private func setupClockZoneMonitor() {
        clockZoneMonitor?.stop()
        clockZoneMonitor = nil
        clockExitTask?.cancel()
        clockExitTask = nil

        guard config.clockZoneFixEnabled && hidingBackend == .assessmentMode else {
            if clockZoneActive {
                clockZoneActive = false
                if !isExpanded || (!includeAlwaysHidden && AllowListPlanner.hasAnyAlwaysHiddenPolicy(config: config)) || !config.hiddenSystemItems.isEmpty {
                    Task { await applyAllowList() }
                }
            }
            return
        }

        let monitor = ClockZoneMonitor(configuredWidth: config.clockZoneWidth) { [weak self] inside in
            self?.handleClockZoneTransition(inside: inside)
        }
        monitor.start()
        clockZoneMonitor = monitor
    }

    private func handleClockZoneTransition(inside: Bool) {
        if inside {
            clockExitTask?.cancel()
            clockExitTask = nil
            guard !isExpanded || assertionActive else { return }
            guard !clockZoneActive else { return }
            clockZoneActive = true
            releaseAssertion()
        } else {
            clockExitTask?.cancel()
            clockExitTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                self.clockExitTask = nil
                guard self.clockZoneActive else { return }
                self.clockZoneActive = false
                if !self.isExpanded || (!self.includeAlwaysHidden && AllowListPlanner.hasAnyAlwaysHiddenPolicy(config: self.config)) || !self.config.hiddenSystemItems.isEmpty {
                    await self.applyAllowList()
                }
            }
        }
    }

    private func scheduleAutoRehideIfNeeded() {
        autoRehideTask?.cancel()
        autoRehideTask = nil
        let delay = config.autoRehideSeconds
        guard delay > 0, isExpanded, !isFloatingBarVisible else { return }

        autoRehideTask = Task { [weak self] in
            var remaining = delay
            while remaining > 0 && !Task.isCancelled {
                let step = min(0.5, remaining)
                try? await Task.sleep(for: .seconds(step))
                guard !Task.isCancelled, let self else { return }
                guard self.isExpanded, !self.isFloatingBarVisible else { return }

                if self.revealTask != nil || self.isPointerOverBarOrMenuBar() {
                    remaining = delay
                } else {
                    remaining -= step
                }
            }
            guard !Task.isCancelled, let self else { return }
            if self.isExpanded && !self.isFloatingBarVisible && self.revealTask == nil {
                await self.collapse()
            }
        }
    }

    private func isPointerOverBarOrMenuBar() -> Bool {
        if isPointerInsideFloatingBar?() == true {
            return true
        }
        let loc = NSEvent.mouseLocation
        return NSScreen.screens.contains { screen in
            let barHeight = max(28, screen.frame.maxY - screen.visibleFrame.maxY)
            return loc.x >= screen.frame.minX &&
                loc.x <= screen.frame.maxX &&
                loc.y >= screen.frame.maxY - barHeight &&
                loc.y <= screen.frame.maxY + 2
        }
    }

    // MARK: - Hotkeys

    private func setupHotKeys() {
        globalHotKey?.stop()
        globalHotKey = GlobalHotKey(
            toggle: config.toggleHotKey,
            search: config.searchHotKey
        ) { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggle:
                if self.config.revealMode == .floatingBar {
                    self.onRequestToggleFloatingBar?(false)
                } else {
                    Task { await self.toggle(includeAlwaysHidden: false) }
                }
            case .search:
                self.onRequestToggleFloatingBar?(true)
            }
        }
        syncHotKeyRegistrationFlags()
    }

    // MARK: - Workspace & Screen Observers

    private func observeSystemEvents() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let launchObserver = wsCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.handleApplicationLaunch(app) }
        }
        workspaceObservers.append(launchObserver)

        let terminateObserver = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.handleApplicationTerminate(app) }
        }
        workspaceObservers.append(terminateObserver)

        let wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clockZoneMonitor?.refreshClockWidth()
                self?.scheduleRefresh()
            }
        }
        workspaceObservers.append(wakeObserver)

        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clockZoneMonitor?.refreshClockWidth()
                self?.rebuildKnownApps()
            }
        }
        appObservers.append(screenObserver)

        let activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshTrustState()
            }
        }
        appObservers.append(activeObserver)
    }

    private func handleApplicationLaunch(_ app: NSRunningApplication?) {
        guard let app,
              MenuBarInventory.isGUIApp(app),
              let bundleID = app.bundleIdentifier,
              !bundleID.isEmpty,
              !MenuBarInventory.isApple(bundleID),
              bundleID != Bundle.main.bundleIdentifier
        else {
            return
        }

        // On Control Center backend, scan only the newly launched PID so Settings ("Menu bar icons only")
        // discovers new menu bar apps promptly without paying for a full serial/all-app AX rescan.
        if hidingBackend == .controlCenter {
            let pid = app.processIdentifier
            let appName = app.localizedName ?? bundleID
            launchScanTasks[bundleID]?.cancel()
            launchScanTasks[bundleID] = Task { [weak self] in
                for delay in [1, 4] {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
                        if !Task.isCancelled {
                            self.launchScanTasks[bundleID] = nil
                        }
                        return
                    }
                    if self.isTrusted {
                        let items = await MenuBarInventory.scan(pid: pid, bundleID: bundleID, appName: appName)
                        guard !Task.isCancelled else { return }
                        if !items.isEmpty {
                            self.liveItemsByBundle[bundleID] = items
                        }
                    }
                    self.rebuildKnownApps()
                    let effectiveTier = self.config.appRules[bundleID] ?? self.config.defaultVisibility
                    let affectsHiding = effectiveTier != .visible || self.managedHiddenBundles.contains(bundleID)
                    if affectsHiding && self.revealTask == nil && !self.clockZoneActive && !self.isExpanded {
                        _ = await self.applyAllowList()
                    }
                    if !(self.liveItemsByBundle[bundleID]?.isEmpty ?? true) {
                        break
                    }
                }
                if !Task.isCancelled {
                    self?.launchScanTasks[bundleID] = nil
                }
            }
            return
        }

        scheduleRefresh()
    }

    private func handleApplicationTerminate(_ app: NSRunningApplication?) {
        if let app {
            let bundleID = app.bundleIdentifier ?? ""
            if bundleID == Bundle.main.bundleIdentifier {
                return
            }
            let isTrackedThirdParty = !bundleID.isEmpty && (
                liveItemsByBundle[bundleID] != nil
                    || managedHiddenBundles.contains(bundleID)
                    || launchScanTasks[bundleID] != nil
                    || config.appRules[bundleID] != nil
            )
            if !isTrackedThirdParty && (!MenuBarInventory.isGUIApp(app) || MenuBarInventory.isApple(bundleID)) {
                return
            }
        }
        if let bundleID = app?.bundleIdentifier, !bundleID.isEmpty {
            launchScanTasks[bundleID]?.cancel()
            launchScanTasks[bundleID] = nil
            if let pid = app?.processIdentifier, let existing = liveItemsByBundle[bundleID] {
                let remaining = existing.filter { $0.pid != pid }
                if remaining.isEmpty {
                    liveItemsByBundle.removeValue(forKey: bundleID)
                } else {
                    liveItemsByBundle[bundleID] = remaining
                }
            }
        }
        rebuildKnownApps()
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            await self.rescan(includeAXInventory: false, syncProtectionIndicator: false)
            if self.revealTask == nil && !self.clockZoneActive && !self.isExpanded {
                _ = await self.applyAllowList()
            }
        }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            for delay in [1, 4] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                let needsAXInventory = self.hidingBackend != .controlCenter || self.config.defaultVisibility != .visible
                await self.rescan(includeAXInventory: needsAXInventory)
                if self.revealTask == nil && !self.clockZoneActive && !self.isExpanded {
                    _ = await self.applyAllowList()
                }
            }
        }
    }

    // MARK: - Local IPC Server

    private func syncIPCServer() {
        let socketPath = IPCTransport.defaultSocketPath
        ipcSocketPath = socketPath

        if !config.ipcEnabled {
            ipcServer?.stop()
            ipcServer = nil
            ipcServerActive = false
            return
        }

        if ipcServer != nil {
            return
        }

        let server = LocalIPCServer(socketPath: socketPath) { [weak self] request in
            guard let self else {
                return .failure(id: request.id, code: "shutting_down", message: "BarX is shutting down.")
            }
            return await self.handleIPCRequest(request)
        }

        do {
            try server.start()
            ipcServer = server
            ipcServerActive = true
        } catch {
            log.error("Failed to start IPC server: \(error.localizedDescription, privacy: .public)")
            ipcServerActive = false
            statusMessage = "IPC socket unavailable: \(error.localizedDescription)"
        }
    }

    private func syncHotKeyRegistrationFlags() {
        toggleHotKeyRegistered = globalHotKey?.toggleRegistered == true
        searchHotKeyRegistered = globalHotKey?.searchRegistered == true
    }

    private func handleIPCRequest(_ request: IPCRequest) async -> IPCResponse {
        guard config.ipcEnabled && ipcServer != nil else {
            return .failure(id: request.id, code: "ipc_disabled", message: "BarX IPC server is disabled.")
        }
        switch request.command {
        case .ping:
            return .success(id: request.id, result: .pong(version: appBuildVersion))

        case .status:
            let payload = IPCStatusPayload(
                version: appBuildVersion,
                isExpanded: isExpanded,
                includeAlwaysHidden: includeAlwaysHidden,
                allowListAvailable: effectiveCanHide,
                assertionActive: assertionActive,
                clockZoneActive: clockZoneActive,
                hideProtectionIndicator: config.hideProtectionIndicator,
                visibleCount: visibleApps.count,
                hiddenCount: hiddenApps.count,
                alwaysHiddenCount: alwaysHiddenApps.count,
                socketPath: ipcSocketPath,
                isTrusted: isTrusted,
                hidingBackend: hidingBackend,
                needsMenuBarAccess: needsMenuBarAccess
            )
            return .success(id: request.id, result: .status(payload))

        case let .list(tier, runningOnly):
            await rescan()
            var items: [IPCItemPayload] = managedThirdPartyApps.compactMap { app in
                if runningOnly && !app.isRunning { return nil }
                if let tier, app.tier != tier { return nil }
                return IPCItemPayload(
                    bundleID: app.bundleID,
                    displayName: app.appName,
                    tier: app.tier,
                    isRunning: app.isRunning,
                    isApple: app.isApple,
                    isSystemItem: false,
                    systemItemID: nil,
                    disallowedBySystemSettings: app.disallowedBySystemSettings,
                    isOffScreenOrNotched: app.isOffScreenOrNotched
                )
            }
            if !runningOnly {
                let sysItems: [(SystemItemID, String)] = [
                    (.clock, "Clock"),
                    (.sound, "Sound"),
                    (.wifi, "Wi-Fi"),
                    (.controlCenter, "Control Center"),
                ]
                for (sysID, name) in sysItems {
                    let effectiveTier: VisibilityTier = (hidingBackend == .assessmentMode && config.hiddenSystemItems.contains(sysID.rawValue)) ? .hidden : .visible
                    if let tier, effectiveTier != tier { continue }
                    items.append(
                        IPCItemPayload(
                            bundleID: "system:\(sysID.rawValue)",
                            displayName: name,
                            tier: effectiveTier,
                            isRunning: true,
                            isApple: true,
                            isSystemItem: true,
                            systemItemID: sysID.rawValue,
                            disallowedBySystemSettings: false,
                            isOffScreenOrNotched: false
                        )
                    )
                }
            }
            return .success(id: request.id, result: .items(items))

        case let .setVisibility(targets, tier):
            // Validate all targets before mutating any rule.
            var resolvedIDs: [String] = []
            var errors: [String] = []
            for rawTarget in targets {
                switch resolveTarget(rawTarget) {
                case let .success(resolved):
                    resolvedIDs.append(resolved.bundleID)
                case let .failure(error):
                    if case .notFound = error, Self.isBundleIDLike(rawTarget) {
                        resolvedIDs.append(rawTarget)
                    } else {
                        errors.append(error.localizedDescription)
                    }
                }
            }
            guard errors.isEmpty else {
                return .failure(id: request.id, code: "target_error", message: errors.joined(separator: "; "))
            }
            if let saveErr = mutateConfig({ next in
                for id in resolvedIDs {
                    next.appRules[id] = tier
                }
            }) {
                return .failure(id: request.id, code: "persist_failed", message: saveErr)
            }
            statusMessage = nil
            rebuildKnownApps()
            if !isExpanded || !includeAlwaysHidden {
                if let applyErr = await applyAllowList() {
                    return .failure(id: request.id, code: "apply_failed", message: applyErr)
                }
            }
            return .success(id: request.id, result: .updated(targets: resolvedIDs, tier: tier))

        case let .reveal(target):
            switch await reveal(target) {
            case let .success(bundleID):
                return .success(id: request.id, result: .revealed(target: bundleID))
            case let .failure(error):
                return .failure(id: request.id, code: "reveal_failed", message: error.localizedDescription)
            }

        case let .expand(includeAll):
            if let applyErr = await expand(includeAlwaysHidden: includeAll) {
                return .failure(id: request.id, code: "apply_failed", message: applyErr)
            }
            return .success(id: request.id, result: .state(isExpanded: isExpanded, includeAlwaysHidden: includeAlwaysHidden))

        case .collapse:
            if let applyErr = await collapse() {
                return .failure(id: request.id, code: "apply_failed", message: applyErr)
            }
            return .success(id: request.id, result: .state(isExpanded: isExpanded, includeAlwaysHidden: includeAlwaysHidden))

        case let .toggle(includeAll):
            if let applyErr = await toggle(includeAlwaysHidden: includeAll) {
                return .failure(id: request.id, code: "apply_failed", message: applyErr)
            }
            return .success(id: request.id, result: .state(isExpanded: isExpanded, includeAlwaysHidden: includeAlwaysHidden))

        case .getConfig:
            return .success(id: request.id, result: .config(config))

        case let .setConfig(key, value):
            if let error = await applyConfigValue(key: key, value: value) {
                return .failure(id: request.id, code: error.code, message: error.message)
            }
            return .success(id: request.id, result: .config(config))

        case let .indicator(action):
            switch action {
            case .status:
                let current = await protectionService.statusAsync()
                protectionStatus = current
                return .success(id: request.id, result: .indicator(current.toIPCPayload))
            case .hide:
                switch await protectionService.hideAsync() {
                case let .success(updated):
                    protectionStatus = updated
                    if let saveErr = mutateConfig({ $0.hideProtectionIndicator = true }) {
                        return .failure(id: request.id, code: "persist_failed", message: saveErr)
                    }
                    if !isExpanded || !includeAlwaysHidden {
                        if let applyErr = await applyAllowList() {
                            return .failure(id: request.id, code: "apply_failed", message: applyErr)
                        }
                    }
                    return .success(id: request.id, result: .indicator(updated.toIPCPayload))
                case let .failure(error):
                    return .failure(id: request.id, code: "indicator_failed", message: error.localizedDescription)
                }
            case .restore:
                switch await protectionService.restoreAsync() {
                case let .success(updated):
                    protectionStatus = updated
                    if let saveErr = mutateConfig({ $0.hideProtectionIndicator = false }) {
                        return .failure(id: request.id, code: "persist_failed", message: saveErr)
                    }
                    if !isExpanded || !includeAlwaysHidden {
                        if let applyErr = await applyAllowList() {
                            return .failure(id: request.id, code: "apply_failed", message: applyErr)
                        }
                    }
                    return .success(id: request.id, result: .indicator(updated.toIPCPayload))
                case let .failure(error):
                    return .failure(id: request.id, code: "indicator_failed", message: error.localizedDescription)
                }
            }

        case .schema:
            return .success(id: request.id, result: .schema(IPCProtocol.makeSchema(defaultSocketPath: ipcSocketPath)))
        }
    }

    private func applyConfigValue(key: String, value: String) async -> OperationError? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)

        func parseBool(_ s: String) -> Bool? {
            switch s.lowercased() {
            case "true", "1", "yes", "on": return true
            case "false", "0", "no", "off": return false
            default: return nil
            }
        }

        guard let configKey = BarXConfigKey(rawValue: key) else {
            return OperationError(code: "invalid_config", message: "Unknown config key '\(key)'.")
        }

        switch configKey {
        case .defaultVisibility:
            guard let tier = VisibilityTier(rawValue: trimmed) else {
                return OperationError(code: "invalid_config", message: "Invalid defaultVisibility '\(value)'. Expected visible, hidden, or always-hidden.")
            }
            if let err = mutateConfig({ $0.defaultVisibility = tier }) {
                return OperationError(code: "persist_failed", message: err)
            }
            rebuildKnownApps()
            if !isExpanded || !includeAlwaysHidden {
                if let applyErr = await applyAllowList() {
                    return OperationError(code: "apply_failed", message: applyErr)
                }
            }
            return nil

        case .hiddenSystemItems:
            if trimmed.isEmpty {
                if let err = mutateConfig({ $0.hiddenSystemItems = [] }) {
                    return OperationError(code: "persist_failed", message: err)
                }
                if hidingBackend == .assessmentMode && (!isExpanded || !includeAlwaysHidden) {
                    if let applyErr = await applyAllowList() {
                        return OperationError(code: "apply_failed", message: applyErr)
                    }
                }
                return nil
            }
            guard hidingBackend == .assessmentMode else {
                return OperationError(code: "invalid_config", message: "hiddenSystemItems is only supported on the macOS 27.0-27.3 assessment-mode backend.")
            }
            var ids = Set<Int>()
            for part in trimmed.split(separator: ",") {
                guard let id = Int(part.trimmingCharacters(in: .whitespaces)) else {
                    return OperationError(code: "invalid_config", message: "Invalid system item ID '\(part)'. Expected comma-separated integers.")
                }
                ids.insert(id)
            }
            if let err = mutateConfig({ $0.hiddenSystemItems = ids }) {
                return OperationError(code: "persist_failed", message: err)
            }
            if !isExpanded || !includeAlwaysHidden {
                if let applyErr = await applyAllowList() {
                    return OperationError(code: "apply_failed", message: applyErr)
                }
            }
            return nil

        case .revealMode:
            guard let mode = RevealMode(rawValue: trimmed) else {
                return OperationError(code: "invalid_config", message: "Invalid revealMode '\(value)'. Expected floating-bar or inline-expand.")
            }
            if let err = mutateConfig({ $0.revealMode = mode }) {
                return OperationError(code: "persist_failed", message: err)
            }
            return nil

        case .autoRehideSeconds:
            guard let seconds = Double(trimmed), seconds >= 0, seconds <= 300 else {
                return OperationError(code: "invalid_config", message: "Invalid autoRehideSeconds '\(value)'. Expected a number between 0 and 300.")
            }
            if let err = mutateConfig({ $0.autoRehideSeconds = seconds }) {
                return OperationError(code: "persist_failed", message: err)
            }
            return nil

        case .hoverToReveal:
            guard let flag = parseBool(trimmed) else {
                return OperationError(code: "invalid_config", message: "Invalid hoverToReveal '\(value)'. Expected true or false.")
            }
            if let err = mutateConfig({ $0.hoverToReveal = flag }) {
                return OperationError(code: "persist_failed", message: err)
            }
            return nil

        case .clockZoneFixEnabled:
            guard let flag = parseBool(trimmed) else {
                return OperationError(code: "invalid_config", message: "Invalid clockZoneFixEnabled '\(value)'. Expected true or false.")
            }
            if let err = mutateConfig({ $0.clockZoneFixEnabled = flag }) {
                return OperationError(code: "persist_failed", message: err)
            }
            setupClockZoneMonitor()
            return nil

        case .clockZoneWidth:
            guard let width = Double(trimmed), width >= 140, width <= 360 else {
                return OperationError(code: "invalid_config", message: "Invalid clockZoneWidth '\(value)'. Expected a number between 140 and 360.")
            }
            if let err = mutateConfig({ $0.clockZoneWidth = width }) {
                return OperationError(code: "persist_failed", message: err)
            }
            clockZoneMonitor?.updateConfiguredWidth(width)
            return nil

        case .hideProtectionIndicator:
            guard let flag = parseBool(trimmed) else {
                return OperationError(code: "invalid_config", message: "Invalid hideProtectionIndicator '\(value)'. Expected true or false.")
            }
            return await applyProtectionIndicatorChange(hidden: flag, navigateOnDenied: false)

        case .ipcEnabled:
            guard let flag = parseBool(trimmed) else {
                return OperationError(code: "invalid_config", message: "Invalid ipcEnabled '\(value)'. Expected true or false.")
            }
            if let err = mutateConfig({ $0.ipcEnabled = flag }) {
                return OperationError(code: "persist_failed", message: err)
            }
            syncIPCServer()
            return nil

        case .iconStyle:
            guard let style = StatusIconStyle(rawValue: trimmed) else {
                return OperationError(code: "invalid_config", message: "Invalid iconStyle '\(value)'. Expected ellipsis, chevron, dots, or slider.")
            }
            if let err = mutateConfig({ $0.iconStyle = style }) {
                return OperationError(code: "persist_failed", message: err)
            }
            return nil
        }
    }

    @discardableResult
    private func mutateConfig(_ transform: (inout BarXConfig) -> Void) -> String? {
        var next = config
        transform(&next)
        guard next != config else { return nil }
        do {
            try configStore.save(next)
            config = next
            return nil
        } catch {
            log.error("Failed to save config: \(error.localizedDescription, privacy: .public)")
            let message = "Could not save settings: \(error.localizedDescription)"
            statusMessage = message
            return message
        }
    }

    private static func iconForBundleID(_ bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
