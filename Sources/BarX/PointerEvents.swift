import AppKit
import Darwin

/// Synthesized mouse input. Posting events requires Accessibility permission.
@MainActor
enum PointerEvents {
    /// Returns true if the user is holding a mouse button or modifier key that would collide with synthetic input.
    static func isUserInterfering() -> Bool {
        if CGEventSource.buttonState(.hidSystemState, button: .left) {
            return true
        }
        let flags = CGEventSource.flagsState(.hidSystemState)
        let blocking: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        return !flags.intersection(blocking).isEmpty
    }

    /// Returns true when `point` (global CG coordinates, top-left origin) lies inside any screen's menu bar band.
    static func isPointInMenuBar(_ point: CGPoint) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        for screen in NSScreen.screens {
            let frame = screen.frame
            let visible = screen.visibleFrame
            let cgMinX = frame.minX
            let cgMaxX = frame.maxX
            let cgMinY = primaryHeight - frame.maxY
            let inferredHeight = max(24, frame.maxY - visible.maxY)
            let cgMaxY = cgMinY + max(inferredHeight, 44)
            let band = CGRect(x: cgMinX, y: cgMinY, width: cgMaxX - cgMinX, height: cgMaxY - cgMinY)
            if band.contains(point) {
                return true
            }
        }
        return false
    }

    /// Performs the Cmd-drag a person would use to rearrange the menu bar.
    /// Returns false if aborted due to active user input or out-of-bounds coordinates.
    @discardableResult
    static func commandDrag(from start: CGPoint, to end: CGPoint) async -> Bool {
        guard !isUserInterfering(),
              isPointInMenuBar(start),
              isPointInMenuBar(end)
        else { return false }

        return await withCursorRestored {
            let source = CGEventSource(stateID: .hidSystemState)
            post(.mouseMoved, at: start, source: source, flags: .maskCommand)
            await pause(50)
            post(.leftMouseDown, at: start, source: source, flags: .maskCommand)
            await pause(150)
            let steps = 12
            for step in 1...steps {
                let progress = CGFloat(step) / CGFloat(steps)
                let point = CGPoint(
                    x: start.x + (end.x - start.x) * progress,
                    y: start.y + (end.y - start.y) * progress
                )
                post(.leftMouseDragged, at: point, source: source, flags: .maskCommand)
                await pause(20)
            }
            await pause(100)
            post(.leftMouseUp, at: end, source: source, flags: .maskCommand)
            await pause(100)
            return true
        }
    }

    @discardableResult
    static func click(at point: CGPoint) async -> Bool {
        guard !isUserInterfering(),
              isPointInMenuBar(point)
        else { return false }

        return await withCursorRestored {
            let source = CGEventSource(stateID: .hidSystemState)
            post(.mouseMoved, at: point, source: source, flags: [])
            await pause(30)
            post(.leftMouseDown, at: point, source: source, flags: [])
            await pause(30)
            post(.leftMouseUp, at: point, source: source, flags: [])
            return true
        }
    }

    private static func withCursorRestored(_ body: () async -> Bool) async -> Bool {
        let original = CGEvent(source: nil)?.location
        let performed = await body()
        if performed, let original {
            CGWarpMouseCursorPosition(original)
        }
        return performed
    }

    private static func post(_ type: CGEventType, at point: CGPoint, source: CGEventSource?, flags: CGEventFlags) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private static func pause(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }
}

/// Watches for the menu or popover a revealed status item opens.
enum OpenMenuWatcher {
    /// Windows at status-bar level or above. Menus and status item popovers live there.
    static func overlayWindowIDs(of pid: pid_t) -> Set<CGWindowID> {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        let minimumLayer = Int(CGWindowLevelForKey(.statusWindow))
        return Set(windows.compactMap { window -> CGWindowID? in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  (window[kCGWindowLayer as String] as? Int ?? 0) >= minimumLayer
            else { return nil }
            return window[kCGWindowNumber as String] as? CGWindowID
        })
    }

    /// Returns once the app's menu has closed or the process exits.
    /// Gives up after 4s if no overlay ever appears, or 120s max.
    static func waitUntilClosed(pid: pid_t, ignoring baseline: Set<CGWindowID>) async {
        let start = ContinuousClock.now
        var sawMenu = false
        var missedChecks = 0
        while !Task.isCancelled {
            let elapsed = ContinuousClock.now - start
            let pollInterval: Duration = elapsed < .seconds(3) ? .milliseconds(150) : .milliseconds(300)
            try? await Task.sleep(for: pollInterval)
            guard !Task.isCancelled else { return }

            // Stop immediately if the target process exited.
            if kill(pid, 0) != 0 && errno == ESRCH {
                return
            }

            let newOverlays = overlayWindowIDs(of: pid).subtracting(baseline)
            if !newOverlays.isEmpty {
                sawMenu = true
                missedChecks = 0
            } else if sawMenu {
                // Require two consecutive empty reads to avoid closing on transient popover animations.
                missedChecks += 1
                if missedChecks >= 2 {
                    return
                }
            } else if elapsed > .seconds(4) {
                return
            }

            if elapsed > .seconds(120) {
                return
            }
        }
    }
}
