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

@MainActor
@Observable
final class SettingsNavigationState {
    var selectedSection: SettingsSection = .apps
}

struct SettingsView: View {
    let manager: MenuBarManager
    @Bindable var navigation: SettingsNavigationState

    var body: some View {
        HStack(spacing: 0) {
            List(SettingsSection.allCases, selection: $navigation.selectedSection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(width: 185)
            .background(Color(nsColor: .underPageBackgroundColor).opacity(0.45))

            Divider()

            Group {
                switch navigation.selectedSection {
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
    @State private var menuBarIconsOnly = true

    private var scopedApps: [ManagedApp] {
        manager.managedThirdPartyApps.filter { app in
            if manager.isTrusted && menuBarIconsOnly && !app.hasLiveItem && manager.config.appRules[app.bundleID] == nil {
                return false
            }
            return true
        }
    }

    private func filteredApps(in scoped: [ManagedApp]) -> [ManagedApp] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return scoped.filter { app in
            switch filter {
            case .all: break
            case .visible: if app.tier != .visible { return false }
            case .hidden: if app.tier != .hidden { return false }
            case .alwaysHidden: if app.tier != .alwaysHidden { return false }
            }
            if trimmed.isEmpty { return true }
            return Layout.fuzzyMatchScore(
                query: trimmed,
                appName: app.appName,
                bundleID: app.bundleID,
                detail: app.detail
            ) != nil
        }
    }

    private func appCounts(in scoped: [ManagedApp]) -> (visible: Int, hidden: Int, alwaysHidden: Int, disabled: Int) {
        var visible = 0
        var hidden = 0
        var alwaysHidden = 0
        var disabled = 0
        for app in scoped {
            switch app.tier {
            case .visible:
                if !app.disallowedBySystemSettings { visible += 1 }
            case .hidden:
                hidden += 1
            case .alwaysHidden:
                alwaysHidden += 1
            }
            if app.disallowedBySystemSettings {
                disabled += 1
            }
        }
        return (visible, hidden, alwaysHidden, disabled)
    }

    var body: some View {
        let scoped = scopedApps
        let filtered = filteredApps(in: scoped)
        let counts = appCounts(in: scoped)
        let scopedVisibleCount = counts.visible
        let scopedHiddenCount = counts.hidden
        let scopedAlwaysHiddenCount = counts.alwaysHidden
        let disabledInSettingsCount = counts.disabled

        VStack(alignment: .leading, spacing: 12) {
            if !manager.isTrusted {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.orange)
                    Text("Accessibility access (System & App Protection Override) is required to scan and open menu bar icons.")
                        .font(.callout)
                    Spacer()
                    Button("Grant Access...") { manager.openAccessibilitySettings() }
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            } else if manager.needsMenuBarAccess {
                HStack(spacing: 10) {
                    Image(systemName: "menubar.rectangle")
                        .foregroundStyle(.orange)
                    Text("macOS 27.4 requires Menu Bar preferences access to hide icons.")
                        .font(.callout)
                    Spacer()
                    Button("Allow Menu Bar Access...") { _ = manager.requestMenuBarAccess() }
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
                Text("\(scopedVisibleCount) visible, \(scopedHiddenCount) hidden, \(scopedAlwaysHiddenCount) always hidden")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if disabledInSettingsCount > 0 {
                    Text("\(disabledInSettingsCount) disabled in System Settings")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Menu bar icons only", isOn: manager.isTrusted ? $menuBarIconsOnly : .constant(false))
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .disabled(!manager.isTrusted)
            }

            if let msg = manager.statusMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            List(filtered) { app in
                AppTierRow(
                    app: app,
                    onTierChange: { tier in manager.setVisibility(bundleID: app.bundleID, tier: tier) },
                    onReveal: { Task { await manager.reveal(bundleID: app.bundleID) } }
                )
            }
            .listStyle(.inset)
            .overlay {
                if filtered.isEmpty {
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
                    set: { newTier in
                        guard newTier != app.tier else { return }
                        // Defer state mutation off the SwiftUI layout pass to avoid AttributeGraph cycles.
                        Task { @MainActor in
                            onTierChange(newTier)
                        }
                    }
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
    @State private var draftAutoRehideSeconds: Double?

    private var displayedAutoRehideSeconds: Double {
        draftAutoRehideSeconds ?? manager.config.autoRehideSeconds
    }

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
                            get: { displayedAutoRehideSeconds },
                            set: { value in draftAutoRehideSeconds = value }
                        ),
                        in: 0...30,
                        step: 1,
                        onEditingChanged: { editing in
                            if !editing, let value = draftAutoRehideSeconds {
                                draftAutoRehideSeconds = nil
                                if value != manager.config.autoRehideSeconds {
                                    manager.updateConfig { $0.autoRehideSeconds = value }
                                }
                            }
                        }
                    )
                    Text(displayedAutoRehideSeconds == 0 ? "Off" : "\(Int(displayedAutoRehideSeconds))s")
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
                .disabled(manager.hidingBackend != .assessmentMode)
                if manager.hidingBackend != .assessmentMode {
                    Text("Only needed on the macOS 27.0-27.3 assessment-mode backend.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
                .disabled(manager.hidingBackend != .assessmentMode)
                Toggle(
                    "Hide Sound when collapsed",
                    isOn: Binding(
                        get: { manager.config.hiddenSystemItems.contains(SystemItemID.sound.rawValue) },
                        set: { hidden in manager.setSystemItemHidden(.sound, hidden: hidden) }
                    )
                )
                .disabled(manager.hidingBackend != .assessmentMode)
                if manager.hidingBackend != .assessmentMode {
                    Text("Hiding Wi-Fi and Sound requires the macOS 27.0-27.3 assessment-mode backend.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(
                    manager.protectionStatus.fallbackIconLockedByOS
                        ? "Compact Protection Override indicator"
                        : "Hide Protection Override indicator",
                    isOn: Binding(
                        get: { manager.config.hideProtectionIndicator },
                        set: { hidden in manager.setProtectionIndicatorHidden(hidden) }
                    )
                )
                Text(
                    manager.protectionStatus.fallbackIconLockedByOS
                        ? "Replaces the wide blue Live Activity pill with the smaller macOS status icon. macOS 27.4+ requires the remaining icon."
                        : "Hides the macOS 27.3 blue accessibility pill and AXVisualSupportAgent fallback icon. Originals are backed up automatically."
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Keyboard Shortcuts") {
                LabeledContent("Toggle hidden icons") {
                    HStack(spacing: 6) {
                        Text(manager.config.toggleHotKey.displayString)
                        if !manager.toggleHotKeyRegistered {
                            Text("Unavailable (conflict)")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                LabeledContent("Open quick search") {
                    HStack(spacing: 6) {
                        Text(manager.config.searchHotKey.displayString)
                        if !manager.searchHotKeyRegistered {
                            Text("Unavailable (conflict)")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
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
            if !status.universalAccessWritable {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Write access required for Universal Access", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("BarX can read active apps, but macOS blocks writing Universal Access preferences. Grant file access below or add BarX to Full Disk Access, then relaunch BarX.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Grant Universal Access Write...") {
                                if manager.protectionService.requestAccess(for: .universalAccess) {
                                    manager.refreshProtectionStatus()
                                }
                            }
                            Button("Open Full Disk Access...") {
                                manager.openFullDiskAccessSettings()
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("Protection Override Indicator") {
                Toggle(
                    status.fallbackIconLockedByOS
                        ? "Compact Protection Override indicator"
                        : "Hide Protection Override indicator",
                    isOn: Binding(
                        get: { manager.config.hideProtectionIndicator },
                        set: { value in
                            actionMessage = nil
                            manager.setProtectionIndicatorHidden(value)
                        }
                    )
                )

                if status.fallbackIconLockedByOS {
                    Text("Replaces the wide blue Live Activity pill with the smaller monochrome macOS status icon. Apple added com.apple.private.menubar.allow and disable-user-hiding to AXVisualSupportAgent in macOS 27.4, so the remaining icon cannot be hidden rootless.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button("Refresh Status") {
                        actionMessage = nil
                        manager.refreshProtectionStatus()
                    }
                    Button("Restore Original") {
                        actionMessage = nil
                        Task {
                            switch await manager.restoreProtectionIndicator() {
                            case .success:
                                actionMessage = "Restored original indicator settings."
                            case let .failure(error):
                                actionMessage = error.localizedDescription
                            }
                        }
                    }
                }

                if let message = manager.statusMessage ?? actionMessage ?? status.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(manager.statusMessage != nil ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Live Status") {
                LabeledContent("macOS version", value: status.macOSVersion)
                LabeledContent("Private Live Activity API", value: status.apiAvailable ? "Available" : "Unavailable")
                LabeledContent("Blue Live Activity pill", value: status.liveActivityHidden ? "Hidden" : "Visible / default")
                LabeledContent("AXVisualSupportAgent icon") {
                    if status.fallbackIconLockedByOS {
                        Text("Enforced by macOS (cannot hide rootless)")
                            .foregroundStyle(.orange)
                    } else {
                        Text(status.axVisualIconAllowed.map { $0 ? "Visible" : "Hidden" } ?? "Unknown")
                    }
                }
                LabeledContent("Control Center plist", value: status.controlCenterReadable ? "Readable" : "Needs access")
                LabeledContent("Universal Access plist") {
                    Text(
                        status.universalAccessWritable
                            ? "Writable (filesystem)"
                            : (status.universalAccessReadable ? "Read-only (write blocked)" : "Needs access")
                    )
                    .foregroundStyle(status.universalAccessWritable ? Color.green : Color.orange)
                }
                LabeledContent("Backup", value: status.hasBackup ? "Saved (~/.config/hide-ax-indicator/backup.json)" : "None")
                Text("BarX and scripts/hide-ax-indicator.sh share this backup file, so hiding with one tool and restoring with the other works seamlessly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !status.activeClients.isEmpty {
                    LabeledContent("Detected clients (\(status.activeClients.count))") {
                        Text(status.activeClients.map(\.displayName).joined(separator: ", "))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Access") {
                HStack {
                    Button("Grant Control Center Access...") {
                        _ = manager.requestMenuBarAccess()
                    }
                    Button("Grant Universal Access Write...") {
                        if manager.protectionService.requestAccess(for: .universalAccess) {
                            manager.refreshProtectionStatus()
                        }
                    }
                    Button("Open Full Disk Access...") {
                        manager.openFullDiskAccessSettings()
                    }
                }
                Text("BarX saves original values before changing anything. Nothing is modified unless you opt in above. On macOS 27.4, cfprefsd may require Full Disk Access for Universal Access writes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                Text("While enabled, any process running under your macOS user account can connect and invoke BarX's permissions. Turn this off when you do not need CLI or agent automation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                            Button("Grant...") { manager.openAccessibilitySettings() }
                                .controlSize(.small)
                        }
                        Button("Open Settings") {
                            manager.openAccessibilitySettings()
                        }
                        .controlSize(.small)
                    }
                }
                Text("Called \"System & App Protection Override\" on macOS 27.3+. After switching signing identities (such as Apple Development to Developer ID), remove BarX with '-' and re-enable it there.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("Hiding engine") {
                    Text(hidingEngineLabel)
                }

                if manager.hidingBackend == .controlCenter {
                    LabeledContent("Menu Bar access") {
                        HStack(spacing: 8) {
                            Image(systemName: manager.hasMenuBarAccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(manager.hasMenuBarAccess ? .green : .orange)
                            Text(manager.hasMenuBarAccess ? "Allowed" : "Required")
                            if !manager.hasMenuBarAccess {
                                Button("Allow...") { _ = manager.requestMenuBarAccess() }
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                LabeledContent("MenuBarClientCore") {
                    HStack(spacing: 6) {
                        if manager.hidingBackend == .controlCenter {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.secondary)
                            Text("Entitlement-restricted on macOS 27.4+")
                                .foregroundStyle(.secondary)
                        } else {
                            Image(systemName: manager.canHide ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(manager.canHide ? .green : .orange)
                            Text(manager.canHide ? "Available" : "Unavailable")
                        }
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
                LabeledContent("Version") {
                    Text(manager.appBuildVersion)
                        .textSelection(.enabled)
                }
                LabeledContent("Bundle ID", value: Bundle.main.bundleIdentifier ?? "dev.messerschmidt.barx")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loginStatus = SMAppService.mainApp.status
        }
    }

    private var hidingEngineLabel: String {
        switch manager.hidingBackend {
        case .controlCenter:
            return "Control Center (macOS 27.4+)"
        case .assessmentMode:
            return "MenuBarClientCore (macOS 27.0-27.3)"
        case .unavailable:
            return "Unavailable"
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
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let manager: MenuBarManager
    private let navigation = SettingsNavigationState()
    private var window: NSWindow?

    init(manager: MenuBarManager) {
        self.manager = manager
        super.init()
    }

    func show(section: SettingsSection? = nil) {
        if let section {
            navigation.selectedSection = section
        }
        Task { await manager.rescan() }
        let window = self.window ?? makeWindow()
        self.window = window
        window.contentView?.needsLayout = true
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        closing.delegate = nil
        closing.contentViewController = nil
        window = nil
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: SettingsView(manager: manager, navigation: navigation))
        let window = NSWindow(contentViewController: hosting)
        window.title = "BarX Settings"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.minSize = NSSize(width: 680, height: 480)
        window.setContentSize(NSSize(width: 780, height: 540))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }
}
