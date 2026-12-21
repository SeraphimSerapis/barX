import Foundation

public struct RunningAppDescriptor: Sendable, Equatable {
    public let bundleID: String
    public let isApple: Bool
    public let isGUIApp: Bool
    public let isOwnApp: Bool

    public init(bundleID: String, isApple: Bool, isGUIApp: Bool, isOwnApp: Bool) {
        self.bundleID = bundleID
        self.isApple = isApple
        self.isGUIApp = isGUIApp
        self.isOwnApp = isOwnApp
    }
}

public struct BarPresentationState: Sendable, Equatable {
    public let isExpanded: Bool
    public let includeAlwaysHidden: Bool
    public let clockZoneActive: Bool
    public let clickThroughBundleID: String?
    public let clickThroughExclusive: Bool

    public init(
        isExpanded: Bool = false,
        includeAlwaysHidden: Bool = false,
        clockZoneActive: Bool = false,
        clickThroughBundleID: String? = nil,
        clickThroughExclusive: Bool = false
    ) {
        self.isExpanded = isExpanded
        self.includeAlwaysHidden = includeAlwaysHidden
        self.clockZoneActive = clockZoneActive
        self.clickThroughBundleID = clickThroughBundleID
        self.clickThroughExclusive = clickThroughExclusive
    }
}

public struct AllowListPlan: Sendable, Equatable {
    public let allowedBundleIDs: [String]
    public let allowedSystemItems: [Int]
    public let shouldAssertRestriction: Bool

    public init(allowedBundleIDs: [String], allowedSystemItems: [Int], shouldAssertRestriction: Bool) {
        self.allowedBundleIDs = allowedBundleIDs
        self.allowedSystemItems = allowedSystemItems
        self.shouldAssertRestriction = shouldAssertRestriction
    }
}

public enum AllowListPlanner {
    public static let axVisualSupportAgentBundleID = "com.apple.accessibility.AXVisualSupportAgent"

    public static func hasAnyAlwaysHiddenPolicy(config: BarXConfig) -> Bool {
        config.defaultVisibility == .alwaysHidden || config.appRules.values.contains(.alwaysHidden)
    }

    public static func plan(
        config: BarXConfig,
        runningApps: [RunningAppDescriptor],
        presentation: BarPresentationState,
        disallowedBySystemSettings: Set<String> = []
    ) -> AllowListPlan {
        let allowedSystemItems = SystemItemID.allowedIDs(
            excluding: presentation.isExpanded ? [] : config.hiddenSystemItems
        )

        var allowed = Set<String>()
        let guiApps = runningApps.filter { $0.isGUIApp && !$0.bundleID.isEmpty }

        // Always keep own app and allowed Apple GUI apps.
        for app in guiApps {
            if app.isOwnApp {
                allowed.insert(app.bundleID)
            } else if app.isApple {
                if config.hideProtectionIndicator && app.bundleID == axVisualSupportAgentBundleID {
                    continue
                }
                allowed.insert(app.bundleID)
            }
        }

        if let clickThroughID = presentation.clickThroughBundleID,
           !clickThroughID.isEmpty,
           presentation.clickThroughExclusive {
            allowed.insert(clickThroughID)
        } else {
            for app in guiApps where !app.isApple && !app.isOwnApp {
                let tier = config.appRules[app.bundleID] ?? config.defaultVisibility
                if presentation.isExpanded {
                    if presentation.includeAlwaysHidden || tier != .alwaysHidden {
                        allowed.insert(app.bundleID)
                    }
                } else {
                    if tier == .visible && !disallowedBySystemSettings.contains(app.bundleID) {
                        allowed.insert(app.bundleID)
                    }
                }
            }
            if let clickThroughID = presentation.clickThroughBundleID, !clickThroughID.isEmpty {
                allowed.insert(clickThroughID)
            }
        }

        let hasAlwaysHidden = hasAnyAlwaysHiddenPolicy(config: config)
        let shouldAssertRestriction: Bool
        if presentation.clockZoneActive {
            shouldAssertRestriction = false
        } else if presentation.isExpanded && presentation.includeAlwaysHidden {
            shouldAssertRestriction = false
        } else if presentation.isExpanded && !hasAlwaysHidden && config.hiddenSystemItems.isEmpty {
            shouldAssertRestriction = false
        } else {
            shouldAssertRestriction = true
        }

        return AllowListPlan(
            allowedBundleIDs: allowed.sorted(),
            allowedSystemItems: allowedSystemItems,
            shouldAssertRestriction: shouldAssertRestriction
        )
    }

    /// Computes Control Center `trackedApplications` `isAllowed` updates for macOS 27.4+.
    /// Never takes ownership of or re-enables apps that were already disallowed outside BarX.
    public static func controlCenterUpdates(
        desiredHidden: Set<String>,
        previouslyManagedHidden: Set<String>,
        currentTrackedDisallowed: Set<String>
    ) -> (updates: [String: Bool], nextManagedHidden: Set<String>) {
        var updates: [String: Bool] = [:]
        var nextManaged = Set<String>()

        for id in desiredHidden {
            if previouslyManagedHidden.contains(id) {
                nextManaged.insert(id)
                if !currentTrackedDisallowed.contains(id) {
                    updates[id] = false
                }
            } else if !currentTrackedDisallowed.contains(id) {
                nextManaged.insert(id)
                updates[id] = false
            }
        }

        for id in previouslyManagedHidden where !desiredHidden.contains(id) {
            if currentTrackedDisallowed.contains(id) {
                updates[id] = true
            }
        }

        return (updates, nextManaged)
    }
}
