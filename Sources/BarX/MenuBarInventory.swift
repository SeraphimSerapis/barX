import AppKit
import ApplicationServices
import BarXCore

/// Immutable, `Sendable` snapshot of one status item discovered through Accessibility.
/// Intentionally stores no live `AXUIElement` so snapshots can safely cross actor boundaries.
struct ScannedMenuBarItem: Sendable, Equatable {
    let key: ItemKey
    let pid: pid_t
    let bundleID: String
    let appName: String
    let title: String?
    /// Global screen coordinates with a top-left origin, matching CGEvent space.
    let frame: CGRect
}

private struct AppScanTarget: Sendable {
    let pid: pid_t
    let bundleID: String
    let appName: String
}

/// Reads status items through Accessibility off the main thread.
/// macOS 27 draws status items inside MenuBarAgent, so per-app `AXExtrasMenuBar` is the public way to discover them.
enum MenuBarInventory {
    static let perAppTimeoutSeconds: Float = 0.35
    static let pressTimeoutSeconds: Float = 0.25

    static func isApple(_ bundleID: String) -> Bool {
        bundleID.hasPrefix("com.apple.")
    }

    static func isGUIApp(_ app: NSRunningApplication) -> Bool {
        [.regular, .accessory].contains(app.activationPolicy)
    }

    static var controlCenterPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist")
    }

    /// Scans third-party GUI apps off the main thread with bounded concurrency and a tight per-app AX timeout.
    static func scan() async -> [ScannedMenuBarItem] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let targets: [AppScanTarget] = await MainActor.run {
            NSWorkspace.shared.runningApplications.compactMap { app in
                guard app.processIdentifier != ownPID,
                      isGUIApp(app),
                      let bundleID = app.bundleIdentifier,
                      !bundleID.isEmpty,
                      !isApple(bundleID)
                else { return nil }
                return AppScanTarget(
                    pid: app.processIdentifier,
                    bundleID: bundleID,
                    appName: app.localizedName ?? bundleID
                )
            }
        }
        guard !targets.isEmpty else { return [] }

        return await Task.detached(priority: .userInitiated) {
            let maxConcurrency = min(6, targets.count)
            return await withTaskGroup(of: [ScannedMenuBarItem].self) { group in
                var nextIndex = 0
                for _ in 0..<maxConcurrency {
                    let target = targets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        guard !Task.isCancelled else { return [] }
                        return scanApp(target)
                    }
                }

                var results: [ScannedMenuBarItem] = []
                for await batch in group {
                    results.append(contentsOf: batch)
                    if !Task.isCancelled && nextIndex < targets.count {
                        let target = targets[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            guard !Task.isCancelled else { return [] }
                            return scanApp(target)
                        }
                    }
                }
                return results
            }
        }.value
    }

    /// Scans a single app's `AXExtrasMenuBar` off the main thread.
    static func scan(pid: pid_t, bundleID: String, appName: String) async -> [ScannedMenuBarItem] {
        let target = AppScanTarget(pid: pid, bundleID: bundleID, appName: appName)
        return await Task.detached(priority: .userInitiated) {
            scanApp(target)
        }.value
    }

    /// Looks up the live `AXUIElement` on demand and performs `kAXPressAction` off the main thread.
    static func press(pid: pid_t, key: ItemKey) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, pressTimeoutSeconds)
            guard let bar = appElement.element(for: "AXExtrasMenuBar") else {
                return false
            }
            for (index, child) in bar.children.enumerated() {
                let slot = itemSlot(for: child, index: index)
                if slot == key.slot {
                    AXUIElementSetMessagingTimeout(child, pressTimeoutSeconds)
                    switch AXUIElementPerformAction(child, kAXPressAction as CFString) {
                    case .success, .cannotComplete:
                        return true
                    default:
                        return false
                    }
                }
            }
            return false
        }.value
    }

    /// Reads bundle IDs disabled in System Settings -> Menu Bar from Control Center's plist.
    /// Fails soft to an empty set if macOS denies access or the plist is missing.
    static func readDisallowedBundleIDs() -> Set<String> {
        let url = controlCenterPlistURL
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let trackedData = plist["trackedApplications"] as? Data,
              let disallowed = ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: trackedData)
        else {
            return []
        }
        return disallowed
    }

    /// Measures the trailing Clock item frame via AX off the main thread.
    static func measureClockFrame() async -> CGRect? {
        let candidatePIDs: [pid_t] = await MainActor.run {
            let wantedBundles: Set<String> = [
                "com.apple.controlcenter",
                "com.apple.MenuBarAgent",
            ]
            return NSWorkspace.shared.runningApplications.compactMap { app in
                let bundleID = app.bundleIdentifier ?? ""
                let name = app.localizedName ?? ""
                if wantedBundles.contains(bundleID) || name == "MenuBarAgent" || name == "ControlCenter" {
                    return app.processIdentifier
                }
                return nil
            }
        }

        return await Task.detached(priority: .utility) {
            for pid in candidatePIDs {
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appElement, perAppTimeoutSeconds)
                guard let bar = appElement.element(for: "AXExtrasMenuBar") else { continue }
                var bestClockFrame: CGRect?
                var rightmostFrame: CGRect?
                for child in bar.children {
                    AXUIElementSetMessagingTimeout(child, perAppTimeoutSeconds)
                    guard let frame = child.frame, frame.width > 10, frame.height > 10 else { continue }
                    let text = [
                        child.string(for: kAXIdentifierAttribute),
                        child.string(for: kAXTitleAttribute),
                        child.string(for: kAXDescriptionAttribute),
                    ]
                    .compactMap { $0?.lowercased() }
                    .joined(separator: " ")

                    if text.contains("clock") || text.contains("date") || text.contains("time") {
                        bestClockFrame = frame
                        break
                    }
                    if let current = rightmostFrame {
                        if frame.maxX > current.maxX {
                            rightmostFrame = frame
                        }
                    } else {
                        rightmostFrame = frame
                    }
                }
                if let bestClockFrame {
                    return bestClockFrame
                }
                if let rightmostFrame, rightmostFrame.width >= 50 {
                    return rightmostFrame
                }
            }
            return nil
        }.value
    }

    struct ScreenGeometrySnapshot: Sendable {
        struct Entry: Sendable {
            let screenRect: CGRect
            let barRect: CGRect
            let notchRect: CGRect?
        }

        let entries: [Entry]
        let unionBar: CGRect

        func boundsAndNotch(for point: CGPoint? = nil) -> (bounds: CGRect, notchRect: CGRect?) {
            guard !entries.isEmpty else {
                return (CGRect(x: 0, y: 0, width: 1440, height: 38), nil)
            }
            if let point {
                if let exact = entries.first(where: { $0.screenRect.contains(point) }) {
                    return (exact.barRect, exact.notchRect)
                }
                if let xMatch = entries.first(where: { $0.barRect.minX <= point.x && point.x <= $0.barRect.maxX }) {
                    return (xMatch.barRect, xMatch.notchRect)
                }
            }
            return (unionBar, nil)
        }
    }

    /// Captures all connected displays' menu bar bounds and notch rects once for batch checks.
    @MainActor
    static func screenSnapshot() -> ScreenGeometrySnapshot {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return ScreenGeometrySnapshot(entries: [], unionBar: CGRect(x: 0, y: 0, width: 1440, height: 38))
        }
        let primaryHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height

        let entries: [ScreenGeometrySnapshot.Entry] = screens.map { screen in
            let frame = screen.frame
            let visible = screen.visibleFrame
            let cgMinY = primaryHeight - frame.maxY
            let height = max(24, frame.maxY - visible.maxY)
            let screenRect = CGRect(x: frame.minX, y: cgMinY, width: frame.width, height: frame.height)
            let barRect = CGRect(x: frame.minX, y: cgMinY, width: frame.width, height: max(height, 38))
            let notch: CGRect?
            if screen.safeAreaInsets.top > 0,
               let leftArea = screen.auxiliaryTopLeftArea,
               let rightArea = screen.auxiliaryTopRightArea,
               rightArea.minX > leftArea.maxX {
                notch = CGRect(
                    x: leftArea.maxX,
                    y: barRect.minY,
                    width: rightArea.minX - leftArea.maxX,
                    height: max(screen.safeAreaInsets.top, barRect.height)
                )
            } else {
                notch = nil
            }
            return ScreenGeometrySnapshot.Entry(screenRect: screenRect, barRect: barRect, notchRect: notch)
        }

        let unionBar = entries.dropFirst().reduce(entries[0].barRect) { $0.union($1.barRect) }
        return ScreenGeometrySnapshot(entries: entries, unionBar: unionBar)
    }

    /// Menu bar bounds and optional camera-housing notch rect in CG global coordinates (top-left origin).
    @MainActor
    static func menuBarBoundsAndNotch(for point: CGPoint? = nil) -> (bounds: CGRect, notchRect: CGRect?) {
        screenSnapshot().boundsAndNotch(for: point)
    }

    /// Union menu bar bounds in CG global coordinates (top-left origin) across connected displays.
    @MainActor
    static func menuBarBounds(for point: CGPoint? = nil) -> CGRect {
        menuBarBoundsAndNotch(for: point).bounds
    }

    private static func scanApp(_ target: AppScanTarget) -> [ScannedMenuBarItem] {
        let appElement = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appElement, perAppTimeoutSeconds)
        guard let bar = appElement.element(for: "AXExtrasMenuBar") else { return [] }

        return bar.children.enumerated().compactMap { index, child in
            AXUIElementSetMessagingTimeout(child, perAppTimeoutSeconds)
            guard let frame = child.frame else { return nil }
            let slot = itemSlot(for: child, index: index)
            let title = [kAXTitleAttribute, kAXDescriptionAttribute]
                .lazy
                .compactMap { child.string(for: $0) }
                .first { !$0.isEmpty }
            return ScannedMenuBarItem(
                key: ItemKey(bundleID: target.bundleID, slot: slot),
                pid: target.pid,
                bundleID: target.bundleID,
                appName: target.appName,
                title: title,
                frame: frame
            )
        }
    }

    private static func itemSlot(for child: AXUIElement, index: Int) -> String {
        if let identifier = child.string(for: kAXIdentifierAttribute), !identifier.isEmpty {
            return identifier
        }
        return "item\(index)"
    }
}

private extension AXUIElement {
    func value(for attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    func element(for attribute: String) -> AXUIElement? {
        guard let value = value(for: attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func string(for attribute: String) -> String? {
        value(for: attribute) as? String
    }

    var children: [AXUIElement] {
        value(for: kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    var frame: CGRect? {
        guard let position = axValue(for: kAXPositionAttribute, type: .cgPoint, default: CGPoint.zero),
              let size = axValue(for: kAXSizeAttribute, type: .cgSize, default: CGSize.zero)
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func axValue<T: BitwiseCopyable>(for attribute: String, type: AXValueType, default initial: T) -> T? {
        guard let value = value(for: attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = initial
        return AXValueGetValue(value as! AXValue, type, &result) ? result : nil
    }
}
