import BarXCore
import SwiftUI

struct FloatingBarView: View {
    let manager: MenuBarManager
    @Binding var searchText: String
    @Binding var showAlwaysHidden: Bool
    @Binding var selectedIndex: Int
    let focusSearchToken: Int
    let onDismiss: () -> Void
    let onOpenSettings: () -> Void
    let onResizeNeeded: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isSearchFocused: Bool
    @State private var hoveredBundleID: String?

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayedApps: [ManagedApp] {
        if isSearching {
            let query = searchText
            return manager.managedThirdPartyApps
                .compactMap { app -> (ManagedApp, Int)? in
                    guard let score = Layout.fuzzyMatchScore(
                        query: query,
                        appName: app.appName,
                        bundleID: app.bundleID,
                        detail: app.detail
                    ) else { return nil }
                    let runningBoost = app.isRunning ? 25 : 0
                    return (app, score + runningBoost)
                }
                .sorted { lhs, rhs in
                    if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                    return lhs.0.appName.localizedCaseInsensitiveCompare(rhs.0.appName) == .orderedAscending
                }
                .map(\.0)
        }

        let hidden = manager.hiddenApps
        if showAlwaysHidden {
            return hidden + manager.alwaysHiddenApps
        }
        return hidden
    }

    var body: some View {
        let apps = displayedApps
        let searching = isSearching
        let alwaysHiddenCount = searching ? 0 : manager.alwaysHiddenApps.count

        VStack(alignment: .leading, spacing: 8) {
            searchHeader

            if apps.isEmpty && (searching || alwaysHiddenCount == 0) {
                emptyState
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                            FloatingBarTile(
                                app: app,
                                isSelected: searching && index == selectedIndex,
                                isHovered: hoveredBundleID == app.bundleID,
                                onActivate: { activateApp(app) },
                                onSetTier: { tier in manager.setVisibility(bundleID: app.bundleID, tier: tier) }
                            )
                            .onHover { hovering in
                                hoveredBundleID = hovering ? app.bundleID : (hoveredBundleID == app.bundleID ? nil : hoveredBundleID)
                            }
                        }

                        if !searching && alwaysHiddenCount > 0 {
                            alwaysHiddenFoldButton(count: alwaysHiddenCount)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 320, maxWidth: 680)
        .background { panelBackground }
        .onAppear {
            if focusSearchToken > 0 {
                isSearchFocused = true
            }
            clampSelection()
        }
        .onChange(of: focusSearchToken) { _, newValue in
            if newValue > 0 {
                isSearchFocused = true
            }
        }
        .onChange(of: searchText) { _, _ in
            selectedIndex = 0
            clampSelection()
            onResizeNeeded()
        }
        .onChange(of: showAlwaysHidden) { _, _ in
            onResizeNeeded()
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard !displayedApps.isEmpty else { return .ignored }
            selectedIndex = max(0, selectedIndex - 1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard !displayedApps.isEmpty else { return .ignored }
            selectedIndex = min(displayedApps.count - 1, selectedIndex + 1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !displayedApps.isEmpty else { return .ignored }
            selectedIndex = min(displayedApps.count - 1, selectedIndex + 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !displayedApps.isEmpty else { return .ignored }
            selectedIndex = max(0, selectedIndex - 1)
            return .handled
        }
        .onKeyPress(.return) {
            guard isSearching, displayedApps.indices.contains(selectedIndex) else { return .ignored }
            activateApp(displayedApps[selectedIndex])
            return .handled
        }
    }

    private var searchHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search menu bar apps...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($isSearchFocused)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            if manager.protectionStatus.apiAvailable || manager.protectionStatus.controlCenterReadable {
                Button {
                    manager.toggleProtectionIndicator()
                } label: {
                    Image(systemName: manager.config.hideProtectionIndicator ? "shield.slash.fill" : "shield")
                        .font(.system(size: 12.5))
                        .foregroundStyle(manager.config.hideProtectionIndicator ? Color.accentColor : Color.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(
                    manager.protectionStatus.fallbackIconLockedByOS
                        ? (manager.config.hideProtectionIndicator
                            ? "Blue Protection Override pill compacted to white status icon. Click to restore."
                            : "Compact Protection Override pill to white status icon")
                        : (manager.config.hideProtectionIndicator
                            ? "Protection Override indicator is hidden. Click to restore."
                            : "Hide Protection Override indicator")
                )
                .accessibilityLabel("Toggle Protection Override indicator")
            }

            Button {
                onDismiss()
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("Open BarX Settings")
            .accessibilityLabel("Open BarX Settings")
        }
    }

    private var emptyState: some View {
        HStack(spacing: 8) {
            Image(systemName: isSearching ? "magnifyingglass" : "menubar.rectangle")
                .foregroundStyle(.secondary)
            Text(isSearching ? "No matching apps." : "No hidden icons right now.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
    }

    private func alwaysHiddenFoldButton(count: Int) -> some View {
        Button {
            if reduceMotion {
                showAlwaysHidden.toggle()
            } else {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showAlwaysHidden.toggle()
                }
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: showAlwaysHidden ? "chevron.left.circle" : "eye.slash")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                Text(showAlwaysHidden ? "Less" : "+\(count)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 58, height: 56)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(showAlwaysHidden ? "Hide always-hidden items" : "Show always-hidden items")
    }

    @ViewBuilder
    private var panelBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Color.clear
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                )
        } else {
            shape
                .fill(.ultraThinMaterial)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                )
        }
        #else
        shape
            .fill(.ultraThinMaterial)
            .overlay(
                shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
        #endif
    }

    private func clampSelection() {
        if displayedApps.isEmpty {
            selectedIndex = 0
        } else {
            selectedIndex = min(max(0, selectedIndex), displayedApps.count - 1)
        }
    }

    private func activateApp(_ app: ManagedApp) {
        onDismiss()
        Task {
            await manager.reveal(bundleID: app.bundleID)
        }
    }
}

private struct FloatingBarTile: View {
    let app: ManagedApp
    let isSelected: Bool
    let isHovered: Bool
    let onActivate: () -> Void
    let onSetTier: (VisibilityTier) -> Void

    var body: some View {
        Button(action: onActivate) {
            VStack(spacing: 4) {
                ZStack(alignment: .bottomTrailing) {
                    if let icon = app.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 28, height: 28)
                    } else {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 22))
                            .frame(width: 28, height: 28)
                    }

                    if app.tier == .alwaysHidden {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(2)
                            .background(Color.secondary, in: Circle())
                    }
                }

                Text(app.appName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(app.isRunning ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 72)
            }
            .frame(width: 76, height: 56)
            .background(tileBackground)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.5)
                }
            }
            .opacity(app.isRunning ? 1.0 : 0.6)
        }
        .buttonStyle(.plain)
        .help(app.detail.map { "\(app.appName): \($0)" } ?? app.appName)
        .contextMenu {
            Button("Open Menu Item") { onActivate() }
                .disabled(!app.isRunning)
            Divider()
            Button("Move to Visible") { onSetTier(.visible) }
            Button("Move to Hidden") { onSetTier(.hidden) }
            Button("Move to Always Hidden") { onSetTier(.alwaysHidden) }
        }
    }

    private var tileBackground: some View {
        let opacity: Double = isSelected ? 0.16 : (isHovered ? 0.11 : 0.0)
        return RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(opacity))
    }
}
