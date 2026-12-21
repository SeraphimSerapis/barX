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

/// Menu bar geometry and Quick Search matching helpers.
public enum Layout {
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
