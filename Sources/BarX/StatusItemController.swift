import AppKit
import BarXCore
import Observation

/// BarX's own status item. Left-click reveals/toggles hidden icons; right-click or Ctrl-click opens the context menu.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let manager: MenuBarManager
    private let floatingBar: FloatingBarController
    private let openSettings: () -> Void
    private let statusItem: NSStatusItem
    private let contextMenu = NSMenu()
    private var trackingArea: NSTrackingArea?
    private var lastClickTime: TimeInterval = 0
    private var isObserving = true
    private var lastSymbolName: String?
    private var lastToolTip: String?

    init(
        manager: MenuBarManager,
        floatingBar: FloatingBarController,
        openSettings: @escaping () -> Void
    ) {
        self.manager = manager
        self.floatingBar = floatingBar
        self.openSettings = openSettings
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.autosaveName = "BarX"

        contextMenu.delegate = self
        contextMenu.autoenablesItems = false

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            installTrackingArea(on: button)
        }

        updateButton()
        observeManager()
    }

    var buttonScreenFrame: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let rectInWindow = button.convert(button.bounds, to: nil)
        return window.convertToScreen(rectInWindow)
    }

    func stop() {
        isObserving = false
        if let area = trackingArea, let button = statusItem.button {
            button.removeTrackingArea(area)
            trackingArea = nil
        }
    }

    private func observeManager() {
        guard isObserving else { return }
        withObservationTracking {
            _ = manager.isExpanded
            _ = manager.isFloatingBarVisible
            _ = manager.config.iconStyle
            _ = manager.config.hoverToReveal
            _ = manager.hiddenApps.count
            _ = manager.alwaysHiddenApps.count
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isObserving else { return }
                self.updateButton()
                self.observeManager()
            }
        }
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let active = manager.isExpanded || manager.isFloatingBarVisible
        let symbolName = symbolName(for: manager.config.iconStyle, active: active)
        if symbolName != lastSymbolName {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "BarX")?
                .withSymbolConfiguration(config)
            image?.isTemplate = true
            button.image = image
            lastSymbolName = symbolName
        }
        let hiddenTotal = manager.hiddenApps.count + manager.alwaysHiddenApps.count
        let hiddenSuffix = hiddenTotal > 0 ? " (\(hiddenTotal) hidden)" : ""
        let toolTip = "BarX\(hiddenSuffix) - \(manager.config.toggleHotKey.displayString) to toggle, \(manager.config.searchHotKey.displayString) to search"
        if toolTip != lastToolTip {
            button.toolTip = toolTip
            lastToolTip = toolTip
        }
    }

    private func symbolName(for style: StatusIconStyle, active: Bool) -> String {
        switch style {
        case .ellipsis:
            return active ? "ellipsis.circle.fill" : "ellipsis.circle"
        case .chevron:
            return active ? "chevron.right.circle.fill" : "chevron.left.circle"
        case .dots:
            return active ? "circle.grid.2x2.fill" : "circle.grid.2x2"
        case .slider:
            return active ? "slider.horizontal.3" : "line.3.horizontal.decrease.circle"
        }
    }

    private func installTrackingArea(on button: NSStatusBarButton) {
        if let existing = trackingArea {
            button.removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        button.addTrackingArea(area)
        trackingArea = area
    }

    @objc(mouseEntered:)
    func mouseEntered(with event: NSEvent) {
        guard manager.config.hoverToReveal else { return }
        if manager.config.revealMode == .floatingBar {
            if !floatingBar.isVisible {
                floatingBar.show(focusSearch: false)
            }
        } else if !manager.isExpanded {
            Task { await manager.expand(includeAlwaysHidden: false) }
        }
    }

    @objc(mouseExited:)
    func mouseExited(with event: NSEvent) {}

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastClickTime < 0.12 {
            return
        }
        lastClickTime = now

        guard let event = NSApp.currentEvent else {
            performPrimaryAction(includeAlwaysHidden: false)
            return
        }

        let isContextClick = event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        if isContextClick {
            if floatingBar.isVisible {
                floatingBar.close()
            }
            statusItem.menu = contextMenu
            sender.performClick(nil)
            statusItem.menu = nil
            return
        }

        let includeAll = event.modifierFlags.contains(.option)
        performPrimaryAction(includeAlwaysHidden: includeAll)
    }

    private func performPrimaryAction(includeAlwaysHidden: Bool) {
        if includeAlwaysHidden {
            floatingBar.close()
            Task { await manager.toggle(includeAlwaysHidden: true) }
            return
        }

        switch manager.config.revealMode {
        case .floatingBar:
            floatingBar.toggle(focusSearch: false)
        case .inlineExpand:
            floatingBar.close()
            Task { await manager.toggle(includeAlwaysHidden: false) }
        }
    }

    // MARK: - Context Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if !manager.isTrusted {
            menu.addItem(makeItem("Grant Accessibility Access...", action: #selector(grantAccess)))
            menu.addItem(.separator())
        } else if manager.needsMenuBarAccess {
            menu.addItem(makeItem("Allow Menu Bar Access...", action: #selector(allowMenuBarAccess)))
            menu.addItem(.separator())
        } else if !manager.effectiveCanHide {
            let note = makeItem("Hiding icons needs macOS 27", action: #selector(noop))
            note.isEnabled = false
            menu.addItem(note)
            menu.addItem(.separator())
        }

        let searchItem = makeItem("Quick Search...", action: #selector(openSearch), key: "k")
        searchItem.keyEquivalentModifierMask = [.option, .command]
        menu.addItem(searchItem)

        let showHidden = makeItem(
            manager.isExpanded ? "Collapse Hidden Icons" : "Show Hidden Icons",
            action: #selector(toggleHidden)
        )
        showHidden.isEnabled = manager.isTrusted && manager.effectiveCanHide
        menu.addItem(showHidden)

        let showAll = makeItem(
            manager.isExpanded && manager.includeAlwaysHidden ? "Hide Always-Hidden Icons" : "Show All Icons (Including Always Hidden)",
            action: #selector(toggleAll)
        )
        showAll.isEnabled = manager.isTrusted && manager.effectiveCanHide
        menu.addItem(showAll)

        menu.addItem(.separator())
        let indicatorTitle = manager.protectionStatus.fallbackIconLockedByOS
            ? "Compact Protection Override Indicator"
            : "Hide Protection Override Indicator"
        let indicatorItem = makeItem(indicatorTitle, action: #selector(toggleProtectionIndicator))
        indicatorItem.state = manager.config.hideProtectionIndicator ? .on : .off
        indicatorItem.isEnabled = manager.protectionStatus.apiAvailable || manager.protectionStatus.controlCenterReadable
        menu.addItem(indicatorItem)

        menu.addItem(.separator())
        menu.addItem(makeItem("Settings...", action: #selector(showSettings), key: ","))
        menu.addItem(.separator())
        let versionItem = makeItem("BarX \(manager.appBuildVersion)", action: #selector(noop))
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(makeItem("Quit BarX", action: #selector(quit), key: "q"))
    }

    private func makeItem(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.target = self
        return menuItem
    }

    @objc private func noop() {}

    @objc private func openSearch() {
        floatingBar.show(focusSearch: true)
    }

    @objc private func toggleHidden() {
        floatingBar.close()
        Task { await manager.toggle(includeAlwaysHidden: false) }
    }

    @objc private func toggleAll() {
        floatingBar.close()
        Task { await manager.toggle(includeAlwaysHidden: true) }
    }

    @objc private func grantAccess() {
        manager.openAccessibilitySettings()
        DispatchQueue.main.async { [weak self] in
            self?.openSettings()
        }
    }

    @objc private func allowMenuBarAccess() {
        floatingBar.close()
        _ = manager.requestMenuBarAccess()
    }

    @objc private func toggleProtectionIndicator() {
        DispatchQueue.main.async { [weak self] in
            self?.manager.toggleProtectionIndicator()
        }
    }

    @objc private func showSettings() {
        floatingBar.close()
        DispatchQueue.main.async { [weak self] in
            self?.openSettings()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
