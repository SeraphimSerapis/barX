import CoreGraphics
import Testing
@testable import BarXCore

struct LayoutTests {
    @Test func detectsNotchOcclusion() {
        let bar = CGRect(x: 0, y: 0, width: 1512, height: 38)
        let notch = CGRect(x: 656, y: 0, width: 200, height: 38)
        let occluded = CGRect(x: 700, y: 6, width: 24, height: 24)
        let clear = CGRect(x: 1100, y: 6, width: 24, height: 24)
        #expect(Layout.isLikelyOffScreenOrNotched(occluded, menuBarBounds: bar, notchRect: notch))
        #expect(!Layout.isLikelyOffScreenOrNotched(clear, menuBarBounds: bar, notchRect: notch))
    }

    @Test func detectsOutOfBoundsAndEmptyFrames() {
        let bar = CGRect(x: 0, y: 0, width: 1512, height: 38)
        #expect(Layout.isLikelyOffScreenOrNotched(.zero, menuBarBounds: bar))
        #expect(Layout.isLikelyOffScreenOrNotched(.null, menuBarBounds: bar))
        #expect(Layout.isLikelyOffScreenOrNotched(CGRect(x: -5, y: 6, width: 24, height: 24), menuBarBounds: bar))
        #expect(Layout.isLikelyOffScreenOrNotched(CGRect(x: 1500, y: 6, width: 24, height: 24), menuBarBounds: bar))
        #expect(Layout.isLikelyOffScreenOrNotched(CGRect(x: 100, y: 40, width: 24, height: 24), menuBarBounds: bar))
    }

    @Test func ranksExactAndPrefixMatchesAboveSubsequence() {
        let exact = Layout.fuzzyMatchScore(query: "slack", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let prefix = Layout.fuzzyMatchScore(query: "sla", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let subseq = Layout.fuzzyMatchScore(query: "slk", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let miss = Layout.fuzzyMatchScore(query: "xyz", appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")

        #expect(exact != nil && prefix != nil && subseq != nil)
        #expect(exact! > prefix!)
        #expect(prefix! > subseq!)
        #expect(miss == nil)
    }

    @Test func itemKeyDescriptionFormatsBundleAndSlot() {
        let key = ItemKey(bundleID: "com.example.app", slot: "item0")
        #expect(key.description == "com.example.app#item0")
    }
}
