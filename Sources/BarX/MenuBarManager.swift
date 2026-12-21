import AppKit
import ApplicationServices
import BarXCore
import Observation
import OSLog

/// Unified model of a managed application across running GUI apps, live AX menu bar items, and saved rules.
struct ManagedApp: Identifiable, Sendable {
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
        }
    }
}

/// Central coordinator for BarX configuration, allow-list enforcement, reveal/notch click-through,
/// clock-zone Notification Center bypass, auto-rehide, indicator override, and local IPC.
@MainActor
@Observable
final class MenuBarManager {
    private(set) var config: BarXConfig
    private(set) var knownApps: [String: ManagedApp] = [:]
    private(set) var disallowedBySystemSettings: Set<String> = []
    private(set) var isTrusted = AXIsProcessTrusted()
    private(set) var isExpanded = true
    private(set) var includeAlwaysHidden = false
    private(set) var isFloatingBarVisible = false
    private(set) var floatingBarFocusSearch = false
    private(set) var clockZoneActive = false
    private(set) var isBusy = false
    private(set) var statusMessage: String?
    private(set) var ipcServerActive = false
    private(set) var ipcSocketPath: String = IPCTransport.defaultSocketPath
    private(set) var protectionStatus: ProtectionOverrideStatus

    let canHide = MenuBarAllowList.isAvailable
    let protectionService = ProtectionOverrideService()

    var onRequestToggleFloatingBar: (@MainActor (_ focusSearch: Bool) -> Void)?
    var onRequestCloseFloatingBar: (@MainActor () -> Void)?
    var isPointerInsideFloatingBar: (@MainActor () -> Bool)?

    var managedThirdPartyApps: [ManagedApp] {
        knownApps.values
            .filter { !$0.isApple && !$0.isOwnApp }
            .sorted { lhs, rhs in
                if lhs.isRunning != rhs.isRunning { return lhs.isRunning && !rhs.isRunning }
                let cmp = lhs.appName.localizedCaseInsensitiveCompare(rhs.appName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.bundleID < rhs.bundleID
            }
    }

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
        token?.isValid == true
    }

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2.0"
    }

    @ObservationIgnored private let configStore: BarXConfigStore
    @ObservationIgnored private var liveItemsByBundle: [String: [ScannedMenuBarItem]] = [:]
    @ObservationIgnored private var token: MenuBarAllowList.Token?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var revealGeneration = 0
    @ObservationIgnored private var revealTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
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

    init(configStore: BarXConfigStore = BarXConfigStore()) {
        self.configStore = configStore
        self.config = configStore.load()
        self.protectionStatus = protectionService.status()
    }

    // MARK: - Lifecycle

    func start() async {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        observeSystemEvents()
        setupHotKeys()
        setupClockZoneMonitor()
        syncIPCServer()

        if config.hideProtectionIndicator {
            if case let .success(updated) = protectionService.hide() {
                protectionStatus = updated
            } else {
                protectionStatus = protectionService.status()
            }
        } else {
            protectionStatus = protectionService.status()
        }

        if !isTrusted {
            requestAccessibility()
            trustPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self else { return }
                    if AXIsProcessTrusted() {
                        self.isTrusted = true
                        await self.rescan()
                        await self.collapse()
                        return
                    }
                }
            }
        } else {
            await rescan()
            await collapse()
        }
    }

    func shutdown() {
        trustPollTask?.cancel()
        trustPollTask = nil
        refreshTask?.cancel()
        refreshTask = nil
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
        isExpanded = true
        includeAlwaysHidden = false
        clockZoneActive = false
    }

    // MARK: - Accessibility & Permissions

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        isTrusted = AXIsProcessTrustedWithOptions(options)
    }

    func refreshProtectionStatus() {
        protectionStatus = protectionService.status()
    }

    // MARK: - Config Mutations

    func updateConfig(_ mutate: (inout BarXConfig) -> Void) {
        let previous = config
        mutate(&config)
        persistConfig()

        if config.clockZoneFixEnabled != previous.clockZoneFixEnabled {
            setupClockZoneMonitor()
        } else if config.clockZoneWidth != previous.clockZoneWidth {
            clockZoneMonitor?.updateConfiguredWidth(config.clockZoneWidth)
        }

        if config.toggleHotKey != previous.toggleHotKey || config.searchHotKey != previous.searchHotKey {
            globalHotKey?.update(toggle: config.toggleHotKey, search: config.searchHotKey)
        }

        if config.ipcEnabled != previous.ipcEnabled {
            syncIPCServer()
        }

        if config.hideProtectionIndicator != previous.hideProtectionIndicator {
            if config.hideProtectionIndicator {
                switch protectionService.hide() {
                case let .success(updated):
                    protectionStatus = updated
                case let .failure(error):
                    statusMessage = error.localizedDescription
                    protectionStatus = protectionService.status()
                }
            } else {
                switch protectionService.restore() {
                case let .success(updated):
                    protectionStatus = updated
                case let .failure(error):
                    statusMessage = error.localizedDescription
                    protectionStatus = protectionService.status()
                }
            }
        }

        rebuildKnownApps()
        if !isExpanded {
            Task { await applyAllowList() }
        }
    }

    func setVisibility(bundleID: String, tier: VisibilityTier) {
        guard !bundleID.isEmpty else { return }
        statusMessage = nil
        config.appRules[bundleID] = tier
        persistConfig()
        rebuildKnownApps()
        if !isExpanded {
            Task { await applyAllowList() }
        }
    }

    func setSystemItemHidden(_ item: SystemItemID, hidden: Bool) {
        if hidden {
            config.hiddenSystemItems.insert(item.rawValue)
        } else {
            config.hiddenSystemItems.remove(item.rawValue)
        }
        persistConfig()
        if !isExpanded {
            Task { await applyAllowList() }
        }
    }

    func setFloatingBarVisibility(visible: Bool, focusSearch: Bool = false) {
        isFloatingBarVisible = visible
        floatingBarFocusSearch = visible && focusSearch
        if visible {
            autoRehideTask?.cancel()
            autoRehideTask = nil
        } else {
            scheduleAutoRehideIfNeeded()
        }
    }

    // MARK: - Expand / Collapse / Toggle

    func toggle(includeAlwaysHidden: Bool = false) async {
        statusMessage = nil
        if isExpanded {
            if includeAlwaysHidden && !self.includeAlwaysHidden {
                await expand(includeAlwaysHidden: true)
            } else {
                await collapse()
            }
        } else {
            await expand(includeAlwaysHidden: includeAlwaysHidden)
        }
    }

    func expand(includeAlwaysHidden: Bool = false) async {
        revealGeneration += 1
        revealTask?.cancel()
        revealTask = nil
        clickThroughBundleID = nil
        clickThroughExclusive = false
        isExpanded = true
        self.includeAlwaysHidden = includeAlwaysHidden

        if includeAlwaysHidden || (config.appRules.values.allSatisfy { $0 != .alwaysHidden } && config.hiddenSystemItems.isEmpty) {
            releaseAssertion()
        } else {
            await applyAllowList()
        }
        scheduleAutoRehideIfNeeded()
    }

    func collapse() async {
        autoRehideTask?.cancel()
        autoRehideTask = nil
        revealGeneration += 1
        revealTask?.cancel()
        revealTask = nil
        clickThroughBundleID = nil
        clickThroughExclusive = false
        isExpanded = false
        includeAlwaysHidden = false

        guard isTrusted, canHide else {
            rebuildKnownApps()
            return
        }
        if token == nil {
            await rescan()
        }
        await applyAllowList()
    }

    // MARK: - Scanning & State Merge

    func rescan() async {
        isTrusted = AXIsProcessTrusted()
        disallowedBySystemSettings = MenuBarInventory.readDisallowedBundleIDs()

        if isTrusted {
            let scanned = await MenuBarInventory.scan()
            liveItemsByBundle = Dictionary(grouping: scanned, by: \.bundleID)
        }
        rebuildKnownApps()
    }

    private func rebuildKnownApps() {
        let running = NSWorkspace.shared.runningApplications.filter(MenuBarInventory.isGUIApp)
        var runningByBundle: [String: NSRunningApplication] = [:]
        for app in running {
            guard let id = app.bundleIdentifier, !id.isEmpty else { continue }
            if runningByBundle[id] == nil {
                runningByBundle[id] = app
            }
        }

        let ownBundleID = Bundle.main.bundleIdentifier
        var allBundleIDs = Set(runningByBundle.keys)
        allBundleIDs.formUnion(liveItemsByBundle.keys)
        allBundleIDs.formUnion(config.appRules.keys)

        let existing = knownApps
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
            let icon = runningApp?.icon ?? prev?.icon ?? Self.iconForBundleID(bundleID)
            let lastFrame = firstLive?.frame ?? prev?.lastFrame
            let offScreen: Bool
            if let frame = firstLive?.frame {
                offScreen = Layout.isLikelyOffScreenOrNotched(frame, menuBarBounds: MenuBarInventory.menuBarBounds(for: CGPoint(x: frame.midX, y: frame.midY)))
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
                livePID: runningApp?.processIdentifier ?? firstLive?.pid,
                liveKeys: liveItems.map(\.key),
                lastFrame: lastFrame,
                isOffScreenOrNotched: offScreen,
                disallowedBySystemSettings: disallowedBySystemSettings.contains(bundleID),
                tier: tier
            )
        }

        knownApps = merged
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

        // Step 1: Temporarily allow the target in the allow-list.
        if wasRestricted && canHide {
            clickThroughBundleID = resolved.bundleID
            clickThroughExclusive = false
            await applyAllowList()
        }

        // Step 2: Poll up to 1.5s for a fresh on-screen drawn frame. Engage exclusive click-through if still notched/collapsed.
        var targetItem: ScannedMenuBarItem?
        let pollStart = ContinuousClock.now
        var usedExclusive = false

        while !Task.isCancelled && activeRevealGen == revealGeneration {
            let scanned = await MenuBarInventory.scan(pid: pid, bundleID: resolved.bundleID, appName: resolved.appName)
            if let first = scanned.first {
                let bounds = MenuBarInventory.menuBarBounds(for: CGPoint(x: first.frame.midX, y: first.frame.midY))
                if !Layout.isLikelyOffScreenOrNotched(first.frame, menuBarBounds: bounds) {
                    targetItem = first
                    break
                }
                targetItem = first
            }

            let elapsed = ContinuousClock.now - pollStart
            if elapsed >= .milliseconds(600) && !usedExclusive && wasRestricted && canHide {
                usedExclusive = true
                clickThroughExclusive = true
                await applyAllowList()
            }
            if elapsed >= .milliseconds(1500) {
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        guard activeRevealGen == revealGeneration else {
            return .success(resolved.bundleID)
        }

        // Never use stale cached coordinates if the app exited or has no live item.
        guard let item = targetItem, let runningApp = NSRunningApplication(processIdentifier: pid), !runningApp.isTerminated else {
            clickThroughBundleID = nil
            clickThroughExclusive = false
            if wasRestricted && canHide {
                await applyAllowList()
            }
            let err = RevealError.noMenuBarItem(resolved.appName)
            statusMessage = err.localizedDescription
            return .failure(err)
        }

        // Step 3: Press via AX off the main thread.
        let pressed = await MenuBarInventory.press(pid: pid, key: item.key)

        // Step 4: Last resort synthetic click ONLY on a fresh, valid, on-screen frame.
        if !pressed {
            let bounds = MenuBarInventory.menuBarBounds(for: CGPoint(x: item.frame.midX, y: item.frame.midY))
            if !Layout.isLikelyOffScreenOrNotched(item.frame, menuBarBounds: bounds) {
                await PointerEvents.click(at: CGPoint(x: item.frame.midX, y: item.frame.midY))
            }
        }

        // Step 5: Watch for menu close, then restore the normal allow-list.
        if wasRestricted && canHide {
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

    func resolveTarget(_ query: String) -> Result<ManagedApp, RevealError> {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return .failure(.notFound(query)) }
        let lowered = needle.lowercased()

        let candidates = managedThirdPartyApps
        if let exactBundle = candidates.first(where: { $0.bundleID.lowercased() == lowered }) {
            return .success(exactBundle)
        }
        if let exactName = candidates.first(where: { $0.appName.lowercased() == lowered }) {
            return .success(exactName)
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

    private func applyAllowList() async {
        guard canHide else { return }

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
            return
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
                return
            }
            let old = token
            token = newToken
            old?.invalidate()
        } catch {
            // Generation guard prevents a stale failed activation from clobbering a newer valid state.
            guard currentGen == generation else { return }
            log.error("Allow-list activation failed: \(error.localizedDescription, privacy: .public)")
            releaseAssertion()
            isExpanded = true
            includeAlwaysHidden = false
            statusMessage = "Could not hide icons: \(error.localizedDescription)"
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

        guard config.clockZoneFixEnabled else {
            if clockZoneActive {
                clockZoneActive = false
                if !isExpanded {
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
                if !self.isExpanded || self.config.appRules.values.contains(.alwaysHidden) || !self.config.hiddenSystemItems.isEmpty {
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

                if self.isPointerOverBarOrMenuBar() {
                    remaining = delay
                } else {
                    remaining -= step
                }
            }
            guard !Task.isCancelled, let self else { return }
            if self.isExpanded && !self.isFloatingBarVisible {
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
    }

    // MARK: - Workspace & Screen Observers

    private func observeSystemEvents() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let launchNames: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ]
        for name in launchNames {
            let observer = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
            workspaceObservers.append(observer)
        }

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
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            for delay in [1, 4] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                await self.rescan()
                if self.revealTask == nil && !self.clockZoneActive && !self.isExpanded {
                    await self.applyAllowList()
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

    private func handleIPCRequest(_ request: IPCRequest) async -> IPCResponse {
        switch request.command {
        case .ping:
            return .success(id: request.id, result: .pong(version: appVersion))

        case .status:
            let payload = IPCStatusPayload(
                version: appVersion,
                isExpanded: isExpanded,
                includeAlwaysHidden: includeAlwaysHidden,
                allowListAvailable: canHide,
                assertionActive: assertionActive,
                clockZoneActive: clockZoneActive,
                hideProtectionIndicator: config.hideProtectionIndicator,
                visibleCount: visibleApps.count,
                hiddenCount: hiddenApps.count,
                alwaysHiddenCount: alwaysHiddenApps.count,
                socketPath: ipcSocketPath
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
            // Include managed system items if not restricted to running third-party only.
            let sysItems: [(SystemItemID, String)] = [
                (.clock, "Clock"),
                (.sound, "Sound"),
                (.wifi, "Wi-Fi"),
                (.controlCenter, "Control Center"),
            ]
            for (sysID, name) in sysItems {
                let effectiveTier: VisibilityTier = config.hiddenSystemItems.contains(sysID.rawValue) ? .hidden : .visible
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
            return .success(id: request.id, result: .items(items))

        case let .setVisibility(targets, tier):
            var updated: [String] = []
            var errors: [String] = []
            for rawTarget in targets {
                if let resolved = try? resolveTarget(rawTarget).get() {
                    setVisibility(bundleID: resolved.bundleID, tier: tier)
                    updated.append(resolved.bundleID)
                } else if rawTarget.contains(".") {
                    // Allow configuring rules for apps not currently running by bundle ID.
                    setVisibility(bundleID: rawTarget, tier: tier)
                    updated.append(rawTarget)
                } else {
                    errors.append("Unknown target '\(rawTarget)'")
                }
            }
            if !errors.isEmpty && updated.isEmpty {
                return .failure(id: request.id, code: "target_not_found", message: errors.joined(separator: "; "))
            }
            return .success(id: request.id, result: .updated(targets: updated, tier: tier))

        case let .reveal(target):
            switch await reveal(target) {
            case let .success(bundleID):
                return .success(id: request.id, result: .revealed(target: bundleID))
            case let .failure(error):
                return .failure(id: request.id, code: "reveal_failed", message: error.localizedDescription)
            }

        case let .expand(includeAll):
            await expand(includeAlwaysHidden: includeAll)
            return .success(id: request.id, result: .state(isExpanded: isExpanded, includeAlwaysHidden: includeAlwaysHidden))

        case .collapse:
            await collapse()
            return .success(id: request.id, result: .state(isExpanded: isExpanded, includeAlwaysHidden: includeAlwaysHidden))

        case let .toggle(includeAll):
            await toggle(includeAlwaysHidden: includeAll)
            return .success(id: request.id, result: .state(isExpanded: isExpanded, includeAlwaysHidden: includeAlwaysHidden))

        case .getConfig:
            return .success(id: request.id, result: .config(config))

        case let .setConfig(key, value):
            if let errorMessage = applyConfigValue(key: key, value: value) {
                return .failure(id: request.id, code: "invalid_config", message: errorMessage)
            }
            return .success(id: request.id, result: .config(config))

        case let .indicator(action):
            switch action {
            case .status:
                refreshProtectionStatus()
                return .success(id: request.id, result: .indicator(protectionStatus.toIPCPayload))
            case .hide:
                switch protectionService.hide() {
                case let .success(updated):
                    protectionStatus = updated
                    config.hideProtectionIndicator = true
                    persistConfig()
                    if !isExpanded { await applyAllowList() }
                    return .success(id: request.id, result: .indicator(updated.toIPCPayload))
                case let .failure(error):
                    return .failure(id: request.id, code: "indicator_failed", message: error.localizedDescription)
                }
            case .restore:
                switch protectionService.restore() {
                case let .success(updated):
                    protectionStatus = updated
                    config.hideProtectionIndicator = false
                    persistConfig()
                    if !isExpanded { await applyAllowList() }
                    return .success(id: request.id, result: .indicator(updated.toIPCPayload))
                case let .failure(error):
                    return .failure(id: request.id, code: "indicator_failed", message: error.localizedDescription)
                }
            }

        case .schema:
            return .success(id: request.id, result: .schema(IPCProtocol.makeSchema(defaultSocketPath: ipcSocketPath)))
        }
    }

    private func applyConfigValue(key: String, value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)

        func parseBool(_ s: String) -> Bool? {
            switch s.lowercased() {
            case "true", "1", "yes", "on": return true
            case "false", "0", "no", "off": return false
            default: return nil
            }
        }

        switch key {
        case "defaultVisibility":
            guard let tier = VisibilityTier(rawValue: trimmed) else {
                return "Invalid defaultVisibility '\(value)'. Expected visible, hidden, or always-hidden."
            }
            updateConfig { $0.defaultVisibility = tier }
            return nil

        case "hiddenSystemItems":
            if trimmed.isEmpty {
                updateConfig { $0.hiddenSystemItems = [] }
                return nil
            }
            var ids = Set<Int>()
            for part in trimmed.split(separator: ",") {
                guard let id = Int(part.trimmingCharacters(in: .whitespaces)) else {
                    return "Invalid system item ID '\(part)'. Expected comma-separated integers."
                }
                ids.insert(id)
            }
            updateConfig { $0.hiddenSystemItems = ids }
            return nil

        case "revealMode":
            guard let mode = RevealMode(rawValue: trimmed) else {
                return "Invalid revealMode '\(value)'. Expected floating-bar or inline-expand."
            }
            updateConfig { $0.revealMode = mode }
            return nil

        case "autoRehideSeconds":
            guard let seconds = Double(trimmed), seconds >= 0, seconds <= 300 else {
                return "Invalid autoRehideSeconds '\(value)'. Expected a number between 0 and 300."
            }
            updateConfig { $0.autoRehideSeconds = seconds }
            return nil

        case "hoverToReveal":
            guard let flag = parseBool(trimmed) else {
                return "Invalid hoverToReveal '\(value)'. Expected true or false."
            }
            updateConfig { $0.hoverToReveal = flag }
            return nil

        case "clockZoneFixEnabled":
            guard let flag = parseBool(trimmed) else {
                return "Invalid clockZoneFixEnabled '\(value)'. Expected true or false."
            }
            updateConfig { $0.clockZoneFixEnabled = flag }
            return nil

        case "clockZoneWidth":
            guard let width = Double(trimmed), width >= 140, width <= 360 else {
                return "Invalid clockZoneWidth '\(value)'. Expected a number between 140 and 360."
            }
            updateConfig { $0.clockZoneWidth = width }
            return nil

        case "hideProtectionIndicator":
            guard let flag = parseBool(trimmed) else {
                return "Invalid hideProtectionIndicator '\(value)'. Expected true or false."
            }
            updateConfig { $0.hideProtectionIndicator = flag }
            return nil

        case "ipcEnabled":
            guard let flag = parseBool(trimmed) else {
                return "Invalid ipcEnabled '\(value)'. Expected true or false."
            }
            updateConfig { $0.ipcEnabled = flag }
            return nil

        case "iconStyle":
            guard let style = StatusIconStyle(rawValue: trimmed) else {
                return "Invalid iconStyle '\(value)'. Expected ellipsis, chevron, dots, or slider."
            }
            updateConfig { $0.iconStyle = style }
            return nil

        default:
            return "Unknown config key '\(key)'."
        }
    }

    private func persistConfig() {
        do {
            try configStore.save(config)
        } catch {
            log.error("Failed to save config: \(error.localizedDescription, privacy: .public)")
            statusMessage = "Could not save settings: \(error.localizedDescription)"
        }
    }

    private static func iconForBundleID(_ bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
