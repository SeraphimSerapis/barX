import Foundation
import Testing
@testable import BarXCore

private let ownApp = RunningAppDescriptor(bundleID: "com.example.barx", isApple: false, isGUIApp: true, isOwnApp: true)
private let finder = RunningAppDescriptor(bundleID: "com.apple.finder", isApple: true, isGUIApp: true, isOwnApp: false)
private let axAgent = RunningAppDescriptor(bundleID: AllowListPlanner.axVisualSupportAgentBundleID, isApple: true, isGUIApp: true, isOwnApp: false)
private let backgroundDaemon = RunningAppDescriptor(bundleID: "com.apple.daemon", isApple: true, isGUIApp: false, isOwnApp: false)
private let thirdPartyBG = RunningAppDescriptor(bundleID: "com.vendor.helper", isApple: false, isGUIApp: false, isOwnApp: false)
private let slack = RunningAppDescriptor(bundleID: "com.tinyspeck.slackmacgap", isApple: false, isGUIApp: true, isOwnApp: false)
private let spotify = RunningAppDescriptor(bundleID: "com.spotify.client", isApple: false, isGUIApp: true, isOwnApp: false)
private let onePassword = RunningAppDescriptor(bundleID: "com.1password.1password", isApple: false, isGUIApp: true, isOwnApp: false)

private let sampleApps = [ownApp, finder, axAgent, backgroundDaemon, thirdPartyBG, slack, spotify, onePassword]

struct AllowListPlannerTests {
    @Test func collapsedFiltersByTierAndExcludesNonGUI() {
        let config = BarXConfig(
            appRules: [
                slack.bundleID: .visible,
                spotify.bundleID: .hidden,
                onePassword.bundleID: .alwaysHidden,
            ],
            defaultVisibility: .visible
        )
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: false)
        )
        #expect(plan.shouldAssertRestriction)
        #expect(plan.allowedBundleIDs.contains(ownApp.bundleID))
        #expect(plan.allowedBundleIDs.contains(finder.bundleID))
        #expect(plan.allowedBundleIDs.contains(slack.bundleID))
        #expect(!plan.allowedBundleIDs.contains(spotify.bundleID))
        #expect(!plan.allowedBundleIDs.contains(onePassword.bundleID))
        #expect(!plan.allowedBundleIDs.contains(backgroundDaemon.bundleID))
        #expect(!plan.allowedBundleIDs.contains(thirdPartyBG.bundleID))
        #expect(plan.allowedBundleIDs == plan.allowedBundleIDs.sorted())
        #expect(Set(plan.allowedBundleIDs).count == plan.allowedBundleIDs.count)
    }

    @Test func collapsedExcludesDisallowedBySystemSettings() {
        let config = BarXConfig(defaultVisibility: .visible)
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: false),
            disallowedBySystemSettings: [slack.bundleID]
        )
        #expect(!plan.allowedBundleIDs.contains(slack.bundleID))
        #expect(plan.allowedBundleIDs.contains(spotify.bundleID))
    }

    @Test func expandedNonAllKeepsAlwaysHiddenOutAndAssertsRestriction() {
        let config = BarXConfig(
            appRules: [
                slack.bundleID: .visible,
                spotify.bundleID: .hidden,
                onePassword.bundleID: .alwaysHidden,
            ]
        )
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: true, includeAlwaysHidden: false)
        )
        #expect(plan.shouldAssertRestriction)
        #expect(plan.allowedBundleIDs.contains(slack.bundleID))
        #expect(plan.allowedBundleIDs.contains(spotify.bundleID))
        #expect(!plan.allowedBundleIDs.contains(onePassword.bundleID))
    }

    @Test func expandedWithAllLiftsRestriction() {
        let config = BarXConfig(appRules: [onePassword.bundleID: .alwaysHidden])
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: true, includeAlwaysHidden: true)
        )
        #expect(!plan.shouldAssertRestriction)
        #expect(plan.allowedBundleIDs.contains(onePassword.bundleID))
    }

    @Test func expandedWithoutAlwaysHiddenOrHiddenSystemItemsLiftsRestriction() {
        let config = BarXConfig(appRules: [slack.bundleID: .hidden], hiddenSystemItems: [])
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: true, includeAlwaysHidden: false)
        )
        #expect(!plan.shouldAssertRestriction)
    }

    @Test func clockZoneActiveLiftsRestriction() {
        let config = BarXConfig(appRules: [spotify.bundleID: .hidden, onePassword.bundleID: .alwaysHidden])
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: false, clockZoneActive: true)
        )
        #expect(!plan.shouldAssertRestriction)
    }

    @Test func hideProtectionIndicatorExcludesAXVisualSupportAgent() {
        let config = BarXConfig(hideProtectionIndicator: true)
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: false)
        )
        #expect(!plan.allowedBundleIDs.contains(axAgent.bundleID))
        #expect(plan.allowedBundleIDs.contains(finder.bundleID))
    }

    @Test func hiddenSystemItemsExcludedOnlyWhenCollapsed() {
        let config = BarXConfig(hiddenSystemItems: [SystemItemID.wifi.rawValue, SystemItemID.sound.rawValue])
        let collapsed = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: false)
        )
        #expect(!collapsed.allowedSystemItems.contains(SystemItemID.wifi.rawValue))
        #expect(!collapsed.allowedSystemItems.contains(SystemItemID.sound.rawValue))
        #expect(collapsed.allowedSystemItems.contains(SystemItemID.clock.rawValue))
        #expect(collapsed.allowedSystemItems.count == 254)

        let expanded = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(isExpanded: true)
        )
        #expect(expanded.allowedSystemItems.count == 256)
    }

    @Test func clickThroughExclusiveAndAdditive() {
        let config = BarXConfig(
            appRules: [
                slack.bundleID: .visible,
                spotify.bundleID: .hidden,
            ]
        )
        let exclusive = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(
                isExpanded: false,
                clickThroughBundleID: spotify.bundleID,
                clickThroughExclusive: true
            )
        )
        #expect(exclusive.allowedBundleIDs.contains(ownApp.bundleID))
        #expect(exclusive.allowedBundleIDs.contains(finder.bundleID))
        #expect(exclusive.allowedBundleIDs.contains(spotify.bundleID))
        #expect(!exclusive.allowedBundleIDs.contains(slack.bundleID))

        let additive = AllowListPlanner.plan(
            config: config,
            runningApps: sampleApps,
            presentation: BarPresentationState(
                isExpanded: false,
                clickThroughBundleID: spotify.bundleID,
                clickThroughExclusive: false
            )
        )
        #expect(additive.allowedBundleIDs.contains(spotify.bundleID))
        #expect(additive.allowedBundleIDs.contains(slack.bundleID))
    }

    @Test func layoutHelpersCoverOffScreenAndFuzzyMatch() {
        let bar = CGRect(x: 0, y: 0, width: 1440, height: 24)
        #expect(!Layout.isLikelyOffScreenOrNotched(CGRect(x: 1200, y: 0, width: 30, height: 24), menuBarBounds: bar))
        #expect(Layout.isLikelyOffScreenOrNotched(CGRect(x: -10, y: 0, width: 30, height: 24), menuBarBounds: bar))
        #expect(Layout.isLikelyOffScreenOrNotched(CGRect(x: 1430, y: 0, width: 30, height: 24), menuBarBounds: bar))
        #expect(Layout.isLikelyOffScreenOrNotched(.zero, menuBarBounds: bar))

        let exact = Layout.fuzzyMatchScore(query: "slack", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap", detail: nil)
        let sub = Layout.fuzzyMatchScore(query: "slk", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap", detail: nil)
        let miss = Layout.fuzzyMatchScore(query: "zzzz", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap", detail: nil)
        #expect(exact != nil && sub != nil)
        #expect(exact! > sub!)
        #expect(miss == nil)
        #expect(Layout.fuzzyMatchScore(query: "", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap", detail: nil) == 0)
    }

    @Test func controlCenterUpdatesPreserveUserDisabledApps() {
        let result = AllowListPlanner.controlCenterUpdates(
            desiredHidden: ["com.example.hideMe", "com.example.userDisabled"],
            previouslyManagedHidden: [],
            currentTrackedDisallowed: ["com.example.userDisabled"]
        )
        #expect(result.updates == ["com.example.hideMe": false])
        #expect(result.nextManagedHidden == ["com.example.hideMe"])
    }

    @Test func controlCenterUpdatesRestoreOnlyManagedApps() {
        let expanded = AllowListPlanner.controlCenterUpdates(
            desiredHidden: ["com.example.always"],
            previouslyManagedHidden: ["com.example.temp", "com.example.always"],
            currentTrackedDisallowed: ["com.example.temp", "com.example.always", "com.example.userDisabled"]
        )
        #expect(expanded.updates == ["com.example.temp": true])
        #expect(expanded.nextManagedHidden == ["com.example.always"])

        // Crash recovery / quit restores all previously managed apps and leaves userDisabled alone.
        let recovered = AllowListPlanner.controlCenterUpdates(
            desiredHidden: [],
            previouslyManagedHidden: ["com.example.temp", "com.example.always"],
            currentTrackedDisallowed: ["com.example.temp", "com.example.always", "com.example.userDisabled"]
        )
        #expect(recovered.updates == ["com.example.temp": true, "com.example.always": true])
        #expect(recovered.nextManagedHidden.isEmpty)
    }

    @Test func defaultAlwaysHiddenKeepsAssertionActiveWhenExpanded() {
        let config = BarXConfig(appRules: [:], defaultVisibility: .alwaysHidden)
        let apps = [
            RunningAppDescriptor(bundleID: "dev.messerschmidt.barx", isApple: false, isGUIApp: true, isOwnApp: true),
            RunningAppDescriptor(bundleID: "com.example.app", isApple: false, isGUIApp: true, isOwnApp: false),
        ]
        let plan = AllowListPlanner.plan(
            config: config,
            runningApps: apps,
            presentation: BarPresentationState(isExpanded: true, includeAlwaysHidden: false)
        )
        #expect(AllowListPlanner.hasAnyAlwaysHiddenPolicy(config: config))
        #expect(plan.shouldAssertRestriction)
        #expect(!plan.allowedBundleIDs.contains("com.example.app"))
    }
}
