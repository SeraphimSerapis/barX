import AppKit
import BarXCore
import ServiceManagement
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case apps
    case menuBar
    case indicator
    case agentCLI
    case general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: return "Apps"
        case .menuBar: return "Menu Bar"
        case .indicator: return "Indicator"
        case .agentCLI: return "Agent & CLI"
        case .general: return "General"
        }
    }

    var systemImage: String {
        switch self {
        case .apps: return "square.grid.2x2"
        case .menuBar: return "menubar.rectangle"
        case .indicator: return "shield.lefthalf.filled"
        case .agentCLI: return "terminal"
        case .general: return "gearshape"
        }
    }
}

struct SettingsView: View {
    let manager: MenuBarManager
    @State private var selectedSection: SettingsSection = .apps

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $selectedSection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 220)
        } detail: {
            Group {
                switch selectedSection {
                case .apps:
                    AppsSettingsPane(manager: manager)
                case .menuBar:
                    MenuBarSettingsPane(manager: manager)
                case .indicator:
                    IndicatorSettingsPane(manager: manager)
                case .agentCLI:
                    AgentCLISettingsPane(manager: manager)
                case .general:
                    GeneralSettingsPane(manager: manager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle(selectedSection.title)
        }
        .frame(minWidth: 680, minHeight: 480)
    }
}

// MARK: - Apps Pane

private enum AppFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case visible = "Visible"
    case hidden = "Hidden"
    case alwaysHidden = "Always Hidden"

    var id: String { rawValue }
}

private struct AppsSettingsPane: View {
    let manager: MenuBarManager
    @State private var searchQuery = ""
    @State private var filter: AppFilter = .all

    private var filteredApps: [ManagedApp] {
        manager.managedThirdPartyApps.filter { app in
            switch filter {
            case .all: break
            case .visible: if app.tier != .visible { return false }
            case .hidden: if app.tier != .hidden { return false }
            case .alwaysHidden: if app.tier != .alwaysHidden { return false }
            }
            let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return true }
            return Layout.fuzzyMatchScore(
                query: trimmed,
                appName: app.appName,
                bundleID: app.bundleID,
                detail: app.detail
            ) != nil
        }
    }

    private var disabledInSettingsCount: Int {
        manager.managedThirdPartyApps.filter(\.disallowedBySystemSettings).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !manager.isTrusted {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.orange)
                    Text("Accessibility access is required to scan and open menu bar icons.")
                        .font(.callout)
                    Spacer()
                    Button("Grant Access...") { manager.requestAccessibility() }
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 10) {
                TextField("Filter apps or bundle IDs...", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)

                Picker("Filter", selection: $filter) {
                    ForEach(AppFilter.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)

                Button {
                    Task { await manager.rescan() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Rescan running apps and menu bar items")
            }

            HStack(spacing: 12) {
                Text("\(manager.visibleApps.count) visible, \(manager.hiddenApps.count) hidden, \(manager.alwaysHiddenApps.count) always hidden")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if disabledInSettingsCount > 0 {
                    Text("\(disabledInSettingsCount) disabled in System Settings")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let msg = manager.statusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }

            List(filteredApps) { app in
                AppTierRow(
                    app: app,
                    onTierChange: { tier in manager.setVisibility(bundleID: app.bundleID, tier: tier) },
                    onReveal: { Task { await manager.reveal(bundleID: app.bundleID) } }
                )
            }
            .listStyle(.inset)
            .overlay {
                if filteredApps.isEmpty {
                    ContentUnavailableView(
                        searchQuery.isEmpty ? "No apps found" : "No matches",
                        systemImage: "menubar.rectangle",
                        description: Text(searchQuery.isEmpty ? "Launch a menu bar app or click refresh." : "Try a different search term or filter.")
                    )
                }
            }
        }
        .padding(16)
    }
}

private struct AppTierRow: View {
    let app: ManagedApp
    let onTierChange: (VisibilityTier) -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let icon = app.icon {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: 18))
                    .frame(width: 24, height: 24)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(app.appName)
                        .font(.body)
                    Circle()
                        .fill(app.isRunning ? Color.green : Color.secondary.opacity(0.35))
                        .frame(width: 6, height: 6)
                        .help(app.isRunning ? "Running" : "Not running")
                    if app.disallowedBySystemSettings {
                        Text("Disabled in Settings")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }
                Text(app.bundleID)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Picker(
                "Visibility",
                selection: Binding(
                    get: { app.tier },
                    set: { onTierChange($0) }
                )
            ) {
                Text("Visible").tag(VisibilityTier.visible)
                Text("Hidden").tag(VisibilityTier.hidden)
                Text("Always Hidden").tag(VisibilityTier.alwaysHidden)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 230)

            Button("Reveal", action: onReveal)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!app.isRunning)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Menu Bar Pane

private struct MenuBarSettingsPane: View {
    let manager: MenuBarManager

    var body: some View {
        Form {
            Section("Behavior") {
                Picker(
                    "Reveal mode",
                    selection: Binding(
                        get: { manager.config.revealMode },
                        set: { value in manager.updateConfig { $0.revealMode = value } }
                    )
                ) {
                    Text("Floating Bar").tag(RevealMode.floatingBar)
                    Text("Inline Expand").tag(RevealMode.inlineExpand)
                }

                HStack {
                    Text("Auto-rehide delay")
                    Slider(
                        value: Binding(
                            get: { manager.config.autoRehideSeconds },
                            set: { value in manager.updateConfig { $0.autoRehideSeconds = value } }
                        ),
                        in: 0...30,
                        step: 1
                    )
                    Text(manager.config.autoRehideSeconds == 0 ? "Off" : "\(Int(manager.config.autoRehideSeconds))s")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }

                Toggle(
                    "Hover over BarX icon to reveal",
                    isOn: Binding(
                        get: { manager.config.hoverToReveal },
                        set: { value in manager.updateConfig { $0.hoverToReveal = value } }
                    )
                )

                Toggle(
                    "Release restriction in Clock zone (Notification Center fix)",
                    isOn: Binding(
                        get: { manager.config.clockZoneFixEnabled },
                        set: { value in manager.updateConfig { $0.clockZoneFixEnabled = value } }
                    )
                )
            }

            Section("Appearance & Defaults") {
                Picker(
                    "BarX icon style",
                    selection: Binding(
                        get: { manager.config.iconStyle },
                        set: { value in manager.updateConfig { $0.iconStyle = value } }
                    )
                ) {
                    Text("Ellipsis").tag(StatusIconStyle.ellipsis)
                    Text("Chevron").tag(StatusIconStyle.chevron)
                    Text("Dots").tag(StatusIconStyle.dots)
                    Text("Slider").tag(StatusIconStyle.slider)
                }

                Picker(
                    "Default visibility for new apps",
                    selection: Binding(
                        get: { manager.config.defaultVisibility },
                        set: { value in manager.updateConfig { $0.defaultVisibility = value } }
                    )
                ) {
                    Text("Visible").tag(VisibilityTier.visible)
                    Text("Hidden").tag(VisibilityTier.hidden)
                    Text("Always Hidden").tag(VisibilityTier.alwaysHidden)
                }
            }

            Section("System Items") {
                Toggle(
                    "Hide Wi-Fi when collapsed",
                    isOn: Binding(
                        get: { manager.config.hiddenSystemItems.contains(SystemItemID.wifi.rawValue) },
                        set: { hidden in manager.setSystemItemHidden(.wifi, hidden: hidden) }
                    )
                )
                Toggle(
                    "Hide Sound when collapsed",
                    isOn: Binding(
                        get: { manager.config.hiddenSystemItems.contains(SystemItemID.sound.rawValue) },
                        set: { hidden in manager.setSystemItemHidden(.sound, hidden: hidden) }
                    )
                )
            }

            Section("Keyboard Shortcuts") {
                LabeledContent("Toggle hidden icons", value: manager.config.toggleHotKey.displayString)
                LabeledContent("Open quick search", value: manager.config.searchHotKey.displayString)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Indicator Pane

private struct IndicatorSettingsPane: View {
    let manager: MenuBarManager
    @State private var actionMessage: String?

    var body: some View {
        let status = manager.protectionStatus
        Form {
            Section("Live Status") {
                LabeledContent("macOS version", value: status.macOSVersion)
                LabeledContent("Private Live Activity API", value: status.apiAvailable ? "Available" : "Unavailable")
                LabeledContent("Blue Live Activity pill", value: status.liveActivityHidden ? "Hidden" : "Visible / default")
                LabeledContent(
                    "AXVisualSupportAgent icon",
                    value: status.axVisualIconAllowed.map { $0 ? "Visible" : "Hidden" } ?? "Unknown"
                )
                LabeledContent("Control Center plist", value: status.controlCenterReadable ? "Readable" : "Needs access")
                LabeledContent("Universal Access plist", value: status.universalAccessReadable ? "Readable" : "Needs access")
                if !status.activeClients.isEmpty {
                    LabeledContent("Detected clients") {
                        Text(status.activeClients.map(\.displayName).joined(separator: ", "))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Override") {
                Toggle(
                    "Hide Protection Override indicator",
                    isOn: Binding(
                        get: { manager.config.hideProtectionIndicator },
                        set: { value in manager.updateConfig { $0.hideProtectionIndicator = value } }
                    )
                )

                HStack {
                    Button("Refresh Status") {
                        manager.refreshProtectionStatus()
                    }
                    Button("Restore Original") {
                        manager.updateConfig { $0.hideProtectionIndicator = false }
                        actionMessage = "Restored original indicator settings."
                    }
                }

                if let message = actionMessage ?? status.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Scoped Access (No Full Disk Access Needed)") {
                HStack {
                    Button("Grant Control Center Access...") {
                        if manager.protectionService.requestAccess(for: .controlCenter) {
                            manager.refreshProtectionStatus()
                        }
                    }
                    Button("Grant Universal Access Read...") {
                        if manager.protectionService.requestAccess(for: .universalAccess) {
                            manager.refreshProtectionStatus()
                        }
                    }
                }
                Text("BarX saves original values before changing anything. Nothing is modified unless you opt in above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            manager.refreshProtectionStatus()
        }
    }
}

// MARK: - Agent & CLI Pane

private struct AgentCLISettingsPane: View {
    let manager: MenuBarManager
    @State private var copiedCommand: String?

    private let commands = [
        "barx status --json",
        "barx list --json",
        "barx hide <app>",
        "barx reveal <app>",
        "barx schema --json",
    ]

    var body: some View {
        Form {
            Section("Local IPC Socket") {
                Toggle(
                    "Enable CLI Socket",
                    isOn: Binding(
                        get: { manager.config.ipcEnabled },
                        set: { value in manager.updateConfig { $0.ipcEnabled = value } }
                    )
                )

                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(manager.ipcServerActive ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 8, height: 8)
                        Text(manager.ipcServerActive ? "Listening" : "Stopped")
                    }
                }

                LabeledContent("Socket path") {
                    Text(manager.ipcSocketPath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Commands") {
                ForEach(commands, id: \.self) { command in
                    HStack {
                        Text(command)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button(copiedCommand == command ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                            copiedCommand = command
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - General Pane

private struct GeneralSettingsPane: View {
    let manager: MenuBarManager
    @State private var loginStatus: SMAppService.Status = SMAppService.mainApp.status
    @State private var loginError: String?

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { loginStatus == .enabled },
            set: { enabled in updateLaunchAtLogin(enabled) }
        )
    }

    var body: some View {
        Form {
            Section("Health Checks") {
                LabeledContent("App location") {
                    HStack(spacing: 6) {
                        Image(systemName: AppLocationCheck.isInApplications ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(AppLocationCheck.isInApplications ? .green : .orange)
                        Text(AppLocationCheck.isInApplications ? "Installed in /Applications" : "Outside /Applications")
                    }
                }
                if !AppLocationCheck.isInApplications {
                    Text(AppLocationCheck.statusDescription)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                LabeledContent("Accessibility trust") {
                    HStack(spacing: 8) {
                        Image(systemName: manager.isTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(manager.isTrusted ? .green : .orange)
                        Text(manager.isTrusted ? "Trusted" : "Not trusted")
                        if !manager.isTrusted {
                            Button("Grant...") { manager.requestAccessibility() }
                                .controlSize(.small)
                        }
                        Button("Open Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }

                LabeledContent("MenuBarClientCore") {
                    HStack(spacing: 6) {
                        Image(systemName: manager.canHide ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(manager.canHide ? .green : .orange)
                        Text(manager.canHide ? "Available" : "Unavailable")
                    }
                }
            }

            Section("Startup") {
                Toggle("Launch at login", isOn: launchAtLoginBinding)

                if loginStatus == .requiresApproval {
                    Text("Approval required in System Settings -> General -> Login Items.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if let loginError {
                    Text(loginError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("About") {
                LabeledContent("Version", value: manager.appVersion)
                LabeledContent("Bundle ID", value: Bundle.main.bundleIdentifier ?? "dev.messerschmidt.barx")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loginStatus = SMAppService.mainApp.status
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        let previous = SMAppService.mainApp.status
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginStatus = SMAppService.mainApp.status
            loginError = nil
        } catch {
            loginStatus = previous
            loginError = "Could not update login item: \(error.localizedDescription)"
        }
    }
}

@MainActor
final class SettingsWindowController {
    private let manager: MenuBarManager
    private var window: NSWindow?

    init(manager: MenuBarManager) {
        self.manager = manager
    }

    func show() {
        Task { await manager.rescan() }
        let window = window ?? makeWindow()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: SettingsView(manager: manager))
        let window = NSWindow(contentViewController: hosting)
        window.title = "BarX"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 680, height: 480)
        window.setContentSize(NSSize(width: 760, height: 540))
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}
