import AppKit
import Observation
import SwiftUI

private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
private final class FloatingBarState {
    var searchText = ""
    var showAlwaysHidden = false
    var selectedIndex = 0
    var focusSearchToken = 0
}

/// Manages the borderless floating bar panel beneath BarX's status item.
@MainActor
final class FloatingBarController {
    private let manager: MenuBarManager
    private let openSettings: () -> Void
    private let anchorFrameProvider: () -> NSRect?
    private let state = FloatingBarState()

    private var panel: FloatingPanel?
    private var hostingController: NSHostingController<FloatingBarContainerView>?
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var escapeKeyMonitor: Any?
    private var isResizeScheduled = false

    var isVisible: Bool {
        panel?.isVisible == true
    }

    init(
        manager: MenuBarManager,
        anchorFrameProvider: @escaping () -> NSRect?,
        openSettings: @escaping () -> Void
    ) {
        self.manager = manager
        self.anchorFrameProvider = anchorFrameProvider
        self.openSettings = openSettings
    }

    func toggle(focusSearch: Bool = false) {
        if isVisible {
            if focusSearch {
                state.focusSearchToken &+= 1
                panel?.makeKey()
                return
            }
            close()
        } else {
            show(focusSearch: focusSearch)
        }
    }

    func show(focusSearch: Bool = false) {
        Task { await manager.rescan() }

        state.searchText = ""
        state.selectedIndex = 0
        if focusSearch {
            state.focusSearchToken &+= 1
        }

        let panel = ensurePanel()
        position(panel)
        panel.orderFrontRegardless()
        if focusSearch {
            NSApp.activate()
            panel.makeKey()
        }
        installDismissMonitors()
        manager.setFloatingBarVisibility(visible: true)
    }

    func close() {
        removeDismissMonitors()
        isResizeScheduled = false
        if let panel {
            panel.orderOut(nil)
            panel.contentViewController = nil
            self.panel = nil
        }
        hostingController = nil
        state.searchText = ""
        state.showAlwaysHidden = false
        state.selectedIndex = 0
        state.focusSearchToken = 0
        manager.setFloatingBarVisibility(visible: false)
    }

    func isPointerInsidePanel() -> Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    private func ensurePanel() -> FloatingPanel {
        if let panel {
            return panel
        }

        let rootView = FloatingBarContainerView(
            manager: manager,
            state: state,
            onDismiss: { [weak self] in self?.close() },
            onOpenSettings: openSettings,
            onResizeNeeded: { [weak self] in
                guard let self, !self.isResizeScheduled else { return }
                self.isResizeScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isResizeScheduled = false
                    guard let panel = self.panel, panel.isVisible else { return }
                    self.position(panel)
                }
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = .preferredContentSize
        hostingController = hosting

        let newPanel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 112),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .statusBar
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.isMovable = false
        newPanel.hidesOnDeactivate = false
        newPanel.contentViewController = hosting
        panel = newPanel
        return newPanel
    }

    private func position(_ panel: FloatingPanel) {
        let fittedSize = hostingController?.sizeThatFits(in: NSSize(width: 680, height: 400))
            ?? NSSize(width: 420, height: 112)
        let panelWidth = min(max(320, fittedSize.width), 680)
        let panelHeight = max(84, fittedSize.height)

        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let anchor = anchorFrameProvider()
        let targetScreen: NSScreen
        if let anchor,
           let matched = screens.first(where: { $0.frame.intersects(anchor) }) {
            targetScreen = matched
        } else {
            let mouse = NSEvent.mouseLocation
            targetScreen = screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? screens[0]
        }

        let visible = targetScreen.visibleFrame
        let margin: CGFloat = 8
        let proposedX: CGFloat
        if let anchor {
            proposedX = anchor.midX - panelWidth / 2
        } else {
            proposedX = visible.maxX - panelWidth - margin
        }

        let minX = visible.minX + margin
        let maxX = visible.maxX - panelWidth - margin
        let x = min(max(minX, proposedX), max(minX, maxX))

        let topEdge: CGFloat
        if let anchor {
            topEdge = anchor.minY - 6
        } else {
            topEdge = visible.maxY - 6
        }
        let y = max(visible.minY + margin, topEdge - panelHeight)

        panel.setFrame(NSRect(x: x, y: y, width: panelWidth, height: panelHeight), display: true)
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let mouse = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                if !panel.frame.contains(mouse) {
                    if let anchor = self.anchorFrameProvider(), anchor.contains(mouse) {
                        return
                    }
                    self.close()
                }
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            let mouse = NSEvent.mouseLocation
            if !panel.frame.contains(mouse) {
                if let anchor = self.anchorFrameProvider(), anchor.contains(mouse) {
                    return event
                }
                self.close()
            }
            return event
        }
        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.close()
                return nil
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
        if let monitor = escapeKeyMonitor {
            NSEvent.removeMonitor(monitor)
            escapeKeyMonitor = nil
        }
    }
}

private struct FloatingBarContainerView: View {
    let manager: MenuBarManager
    @Bindable var state: FloatingBarState
    let onDismiss: () -> Void
    let onOpenSettings: () -> Void
    let onResizeNeeded: () -> Void

    var body: some View {
        FloatingBarView(
            manager: manager,
            searchText: $state.searchText,
            showAlwaysHidden: $state.showAlwaysHidden,
            selectedIndex: $state.selectedIndex,
            focusSearchToken: state.focusSearchToken,
            onDismiss: onDismiss,
            onOpenSettings: onOpenSettings,
            onResizeNeeded: onResizeNeeded
        )
    }
}
