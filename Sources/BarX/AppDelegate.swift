import AppKit
import Darwin

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let manager = MenuBarManager()
    private var statusItem: StatusItemController?
    private var floatingBar: FloatingBarController?
    private lazy var settings = SettingsWindowController(manager: manager)
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two allow-lists would fight over the menu bar.
        if isAnotherInstanceRunning {
            NSApp.terminate(nil)
            return
        }

        NSApp.mainMenu = makeMainMenu()

        let floating = FloatingBarController(
            manager: manager,
            anchorFrameProvider: { [weak self] in
                self?.statusItem?.buttonScreenFrame
            },
            openSettings: { [weak self] in
                self?.settings.show()
            }
        )
        floatingBar = floating

        let controller = StatusItemController(
            manager: manager,
            floatingBar: floating,
            openSettings: { [weak self] in
                self?.settings.show()
            }
        )
        statusItem = controller

        manager.onRequestToggleFloatingBar = { [weak self] focusSearch in
            self?.floatingBar?.toggle(focusSearch: focusSearch)
        }
        manager.onRequestCloseFloatingBar = { [weak self] in
            self?.floatingBar?.close()
        }
        manager.isPointerInsideFloatingBar = { [weak self] in
            self?.floatingBar?.isPointerInsidePanel() == true
        }
        manager.onNeedsIndicatorAccess = { [weak self] in
            self?.settings.show(section: .indicator)
        }

        if !manager.isTrusted || manager.needsMenuBarAccess || !AppLocationCheck.isInApplications {
            settings.show()
        }

        Task { await manager.start() }
        installSignalHandlers()
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            NSApp.terminate(nil)
        }
        term.resume()
        sigtermSource = term

        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler {
            NSApp.terminate(nil)
        }
        intr.resume()
        sigintSource = intr
    }

    func applicationWillTerminate(_ notification: Notification) {
        sigtermSource?.cancel()
        sigtermSource = nil
        sigintSource?.cancel()
        sigintSource = nil
        statusItem?.stop()
        floatingBar?.close()
        manager.shutdown()
    }

    @objc private func openSettingsFromMenu() {
        settings.show()
    }

    private var isAnotherInstanceRunning: Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { $0 != .current }
    }

    /// Accessory apps still need a main menu so Cmd+W, Cmd+Q, and Cmd+, reach the settings window.
    private func makeMainMenu() -> NSMenu {
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(
            title: "Settings...",
            action: #selector(openSettingsFromMenu),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Quit BarX", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let appItem = NSMenuItem()
        appItem.submenu = appMenu

        let mainMenu = NSMenu()
        mainMenu.addItem(appItem)
        return mainMenu
    }
}
