import CoreGraphics
import Testing
@testable import BarXCore

private let a = ItemKey(bundleID: "com.a", slot: "item0")
private let b = ItemKey(bundleID: "com.b", slot: "item0")
private let c = ItemKey(bundleID: "com.c", slot: "item0")
private let d = ItemKey(bundleID: "com.d", slot: "item0")

private func item(_ key: ItemKey, x: CGFloat, width: CGFloat = 30) -> ScannedItem {
    ScannedItem(key: key, frame: CGRect(x: x, y: 0, width: width, height: 24))
}

struct OrderingTests {
    @Test func listsTheItemClosestToTheClockFirst() {
        let order = Layout.rightToLeft([item(a, x: 900), item(b, x: 1100), item(c, x: 1000)])
        #expect(order == [b, c, a])
    }

    @Test func breaksPositionTiesByKeySoOrderIsStable() {
        let order = Layout.rightToLeft([item(b, x: 1000), item(a, x: 1000)])
        #expect(order == [a, b])
    }

    @Test func trustsLivePositions() {
        let order = Layout.reconcile(cached: [a, b, c], scanned: [c, a, b], positionsAreLive: true)
        #expect(order == [c, a, b])
    }

    @Test func keepsCachedOrderWhileItemsAreHidden() {
        // c and d report stale positions; the cache knows better.
        let order = Layout.reconcile(cached: [a, b, c], scanned: [c, b, a, d], positionsAreLive: false)
        #expect(order == [a, b, c, d])
    }

    @Test func dropsItemsWhoseAppQuit() {
        let order = Layout.reconcile(cached: [a, b, c], scanned: [a, c], positionsAreLive: false)
        #expect(order == [a, c])
    }
}

struct VisibilityTests {
    @Test func showsTheFirstNApps() {
        #expect(Layout.visibleBundles(order: [a, b, c, d], visibleCount: 2) == ["com.a", "com.b"])
    }

    @Test func zeroHidesEverything() {
        #expect(Layout.visibleBundles(order: [a, b], visibleCount: 0).isEmpty)
    }

    @Test func negativeCountIsTreatedAsZero() {
        #expect(Layout.visibleBundles(order: [a, b], visibleCount: -3).isEmpty)
    }

    @Test func countPastTheEndShowsEverything() {
        #expect(Layout.visibleBundles(order: [a, b], visibleCount: 10) == ["com.a", "com.b"])
    }

    @Test func appStraddlingTheBoundaryStaysVisible() {
        let secondA = ItemKey(bundleID: "com.a", slot: "item1")
        let visible = Layout.visibleBundles(order: [a, b, secondA, c], visibleCount: 1)
        #expect(visible == ["com.a"])
        #expect(visible.contains(secondA.bundleID))
    }
}

struct MoveTests {
    @Test func movingAwayFromTheClockAnchorsLeftOfThePreviousItem() {
        // [a, b, c, d] with a moved to index 3 becomes [b, c, a, d].
        let move = Layout.move(in: [a, b, c, d], from: 0, to: 3)
        #expect(move == Layout.Move(item: a, anchor: c, side: .left))
    }

    @Test func movingToTheEndAnchorsLeftOfTheLastItem() {
        let move = Layout.move(in: [a, b, c], from: 0, to: 3)
        #expect(move == Layout.Move(item: a, anchor: c, side: .left))
    }

    @Test func movingTowardTheClockAnchorsRightOfTheDisplacedItem() {
        // [a, b, c, d] with d moved to index 1 becomes [a, d, b, c].
        let move = Layout.move(in: [a, b, c, d], from: 3, to: 1)
        #expect(move == Layout.Move(item: d, anchor: b, side: .right))
    }

    @Test func movesThatChangeNothingReturnNil() {
        #expect(Layout.move(in: [a, b, c], from: 1, to: 1) == nil)
        #expect(Layout.move(in: [a, b, c], from: 1, to: 2) == nil)
    }

    @Test func outOfRangeMovesReturnNil() {
        #expect(Layout.move(in: [a, b], from: 2, to: 0) == nil)
        #expect(Layout.move(in: [a, b], from: 0, to: 3) == nil)
        #expect(Layout.move(in: [], from: 0, to: 0) == nil)
    }

    @Test func dropPointHugsTheAnchorEdgeOnTheRequestedSide() {
        let anchor = CGRect(x: 1000, y: 4, width: 30, height: 24)
        #expect(Layout.dropPoint(anchor: anchor, side: .left) == CGPoint(x: 1004, y: 16))
        #expect(Layout.dropPoint(anchor: anchor, side: .right) == CGPoint(x: 1026, y: 16))
    }

    @Test func dropPointStaysInsideNarrowAnchors() {
        let anchor = CGRect(x: 1000, y: 0, width: 8, height: 24)
        #expect(Layout.dropPoint(anchor: anchor, side: .left).x == 1002)
        #expect(Layout.dropPoint(anchor: anchor, side: .right).x == 1006)
    }
}

struct PlacementTests {
    private let anchor = CGRect(x: 1000, y: 4, width: 30, height: 24)

    @Test func adjacentOnTheRequestedSideCounts() {
        let left = CGRect(x: 964, y: 4, width: 30, height: 24)   // 6 pt gap
        let right = CGRect(x: 1036, y: 4, width: 30, height: 24)
        #expect(Layout.isPlaced(left, on: .left, of: anchor))
        #expect(Layout.isPlaced(right, on: .right, of: anchor))
    }

    @Test func slightOverlapCounts() {
        let left = CGRect(x: 972, y: 4, width: 30, height: 24)   // overlaps by 2 pt
        #expect(Layout.isPlaced(left, on: .left, of: anchor))
    }

    @Test func oppositeSideDoesNotCount() {
        let right = CGRect(x: 1036, y: 4, width: 30, height: 24)
        #expect(!Layout.isPlaced(right, on: .left, of: anchor))
    }

    @Test func oneSlotFurtherDoesNotCount() {
        let twoOver = CGRect(x: 930, y: 4, width: 30, height: 24)   // another icon fits in between
        #expect(!Layout.isPlaced(twoOver, on: .left, of: anchor))
    }

    @Test func toleranceBoundaryIsInclusive() {
        let atLimit = CGRect(x: 1040, y: 4, width: 30, height: 24)   // exactly 10 pt gap
        let pastLimit = CGRect(x: 1041, y: 4, width: 30, height: 24)
        #expect(Layout.isPlaced(atLimit, on: .right, of: anchor))
        #expect(!Layout.isPlaced(pastLimit, on: .right, of: anchor))
    }

    @Test func detectsNotchOcclusion() {
        let bar = CGRect(x: 0, y: 0, width: 1512, height: 38)
        let notch = CGRect(x: 656, y: 0, width: 200, height: 38)
        let occluded = CGRect(x: 700, y: 6, width: 24, height: 24)
        let clear = CGRect(x: 1100, y: 6, width: 24, height: 24)
        #expect(Layout.isLikelyOffScreenOrNotched(occluded, menuBarBounds: bar, notchRect: notch))
        #expect(!Layout.isLikelyOffScreenOrNotched(clear, menuBarBounds: bar, notchRect: notch))
    }
}
