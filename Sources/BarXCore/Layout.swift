import CoreGraphics

/// Stable identity for one status item across scans.
public struct ItemKey: Hashable, Sendable, CustomStringConvertible {
    public let bundleID: String
    /// Distinguishes several items owned by the same app.
    public let slot: String

    public init(bundleID: String, slot: String) {
        self.bundleID = bundleID
        self.slot = slot
    }

    public var description: String { "\(bundleID)#\(slot)" }
}

public struct ScannedItem: Sendable, Equatable {
    public let key: ItemKey
    /// Global screen coordinates with a top-left origin, as reported by Accessibility.
    public let frame: CGRect

    public init(key: ItemKey, frame: CGRect) {
        self.key = key
        self.frame = frame
    }
}

/// Pure ordering and visibility rules. Every list here runs right to left: index 0 sits closest to the clock.
public enum Layout {
    public enum Side: Sendable, Equatable {
        case left, right
    }

    /// One ⌘-drag: put `item` immediately on `side` of `anchor`.
    public struct Move: Sendable, Equatable {
        public let item: ItemKey
        public let anchor: ItemKey
        public let side: Side

        public init(item: ItemKey, anchor: ItemKey, side: Side) {
            self.item = item
            self.anchor = anchor
            self.side = side
        }
    }

    public static func rightToLeft(_ items: [ScannedItem]) -> [ItemKey] {
        items.sorted { lhs, rhs in
            if lhs.frame.maxX != rhs.frame.maxX { return lhs.frame.maxX > rhs.frame.maxX }
            return lhs.key.description < rhs.key.description
        }
        .map(\.key)
    }

    /// Hidden items keep reporting the position they had before macOS hid them, so a scan taken while
    /// anything is hidden can't be trusted for order. In that case the cached order wins, gone items drop
    /// out, and new items join at the hidden end, where macOS would have placed them anyway.
    public static func reconcile(cached: [ItemKey], scanned: [ItemKey], positionsAreLive: Bool) -> [ItemKey] {
        if positionsAreLive { return scanned }
        let present = Set(scanned)
        let kept = cached.filter(present.contains)
        let known = Set(kept)
        return kept + scanned.filter { !known.contains($0) }
    }

    /// macOS hides per app, so an app stays visible when any of its items falls inside the visible count.
    public static func visibleBundles(order: [ItemKey], visibleCount: Int) -> Set<String> {
        Set(order.prefix(max(0, visibleCount)).map(\.bundleID))
    }

    /// Translates a list move into a menu bar drag. Uses SwiftUI `onMove` semantics: `destination` is an
    /// index into the list before the item is removed. Returns nil when the move changes nothing.
    public static func move(in order: [ItemKey], from source: Int, to destination: Int) -> Move? {
        guard order.indices.contains(source),
              (0...order.count).contains(destination),
              destination != source,
              destination != source + 1
        else { return nil }

        let item = order[source]
        if destination > source {
            // Moving away from the clock: it ends up just left of the item now in front of it.
            return Move(item: item, anchor: order[destination - 1], side: .left)
        } else {
            // Moving toward the clock: it ends up just right of the item it displaces.
            return Move(item: item, anchor: order[destination], side: .right)
        }
    }

    /// Whether `item` sits directly on `side` of `anchor`. Judged from frames rather than list order
    /// because Accessibility still reports icons the user turned off in System Settings, frozen at their
    /// old position, and such a phantom can sit between two real neighbours in the list.
    public static func isPlaced(_ item: CGRect, on side: Side, of anchor: CGRect) -> Bool {
        let gap = side == .left ? anchor.minX - item.maxX : item.minX - anchor.maxX
        return (-adjacencyTolerance...adjacencyTolerance).contains(gap)
    }

    /// Neighbouring icons sit a few points apart and sometimes overlap slightly. 10 points is less than
    /// any icon is wide, so an item one slot further away never passes.
    static let adjacencyTolerance: CGFloat = 10

    /// Where to release a dragged item so macOS drops it on `side` of the anchor. Releasing over the
    /// anchor's left edge inserts before it, over its right edge after it.
    public static func dropPoint(anchor: CGRect, side: Side) -> CGPoint {
        let inset = min(4, anchor.width / 4)
        let x = side == .left ? anchor.minX + inset : anchor.maxX - inset
        return CGPoint(x: x, y: anchor.midY)
    }

    /// Returns true when `frame` is empty, null, clipped outside `menuBarBounds`, or occluded by `notchRect`.
    public static func isLikelyOffScreenOrNotched(_ frame: CGRect, menuBarBounds: CGRect, notchRect: CGRect? = nil) -> Bool {
        if frame.isNull || frame.isEmpty || menuBarBounds.isNull || menuBarBounds.isEmpty {
            return true
        }
        if frame.minX < menuBarBounds.minX || frame.maxX > menuBarBounds.maxX {
            return true
        }
        if frame.maxY <= menuBarBounds.minY || frame.minY >= menuBarBounds.maxY {
            return true
        }
        if let notchRect, !notchRect.isNull, !notchRect.isEmpty, frame.intersects(notchRect) {
            return true
        }
        return false
    }

    /// Scores a search query against an item's name, bundle ID, and optional detail string.
    /// Higher is better; returns `nil` if none of the fields match.
    public static func fuzzyMatchScore(
        query: String,
        appName: String,
        bundleID: String,
        detail: String? = nil
    ) -> Int? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if needle.isEmpty {
            return 0
        }

        let nameScore = fieldScore(needle: needle, haystack: appName.lowercased(), weight: 300)
        let bundleScore = fieldScore(needle: needle, haystack: bundleID.lowercased(), weight: 200)
        let lastSegment = bundleID.split(separator: ".").last.map { String($0).lowercased() } ?? ""
        let segmentScore = lastSegment.isEmpty ? nil : fieldScore(needle: needle, haystack: lastSegment, weight: 250)
        let detailScore = detail.flatMap { fieldScore(needle: needle, haystack: $0.lowercased(), weight: 100) }

        return [nameScore, bundleScore, segmentScore, detailScore].compactMap { $0 }.max()
    }

    private static func fieldScore(needle: String, haystack: String, weight: Int) -> Int? {
        guard !haystack.isEmpty else { return nil }
        if haystack == needle {
            return weight + 200
        }
        if haystack.hasPrefix(needle) {
            return weight + 150 - min(50, haystack.count - needle.count)
        }
        if let range = haystack.range(of: needle) {
            let offset = haystack.distance(from: haystack.startIndex, to: range.lowerBound)
            let isBoundary: Bool
            if range.lowerBound == haystack.startIndex {
                isBoundary = true
            } else {
                let prev = haystack[haystack.index(before: range.lowerBound)]
                isBoundary = prev == " " || prev == "." || prev == "-" || prev == "_" || prev == "/"
            }
            return weight + (isBoundary ? 110 : 70) - min(40, offset)
        }

        // Ordered subsequence match with bonus for consecutive characters and word boundaries.
        var hIndex = haystack.startIndex
        var prevMatch: String.Index?
        var bonus = 0
        for ch in needle {
            guard let found = haystack[hIndex...].firstIndex(of: ch) else {
                return nil
            }
            if let prev = prevMatch, haystack.index(after: prev) == found {
                bonus += 8
            } else if found == haystack.startIndex {
                bonus += 6
            } else {
                let before = haystack[haystack.index(before: found)]
                if before == " " || before == "." || before == "-" || before == "_" || before == "/" {
                    bonus += 6
                }
            }
            prevMatch = found
            hIndex = haystack.index(after: found)
        }
        return max(1, weight / 3 + bonus - min(30, haystack.count - needle.count))
    }
}
