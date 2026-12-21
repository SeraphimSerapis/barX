import AppKit
import Foundation

/// Monitors pointer entry into the trailing Clock/Notification Center strip of any display's menu bar.
/// Emits state changes only on enter/exit transitions.
@MainActor
final class ClockZoneMonitor {
    private static let minZoneWidth: CGFloat = 140
    private static let maxZoneWidth: CGFloat = 360
    private static let clockMargin: CGFloat = 30

    private let onChange: @MainActor (Bool) -> Void
    private var configuredWidth: CGFloat
    private var measuredWidth: CGFloat?
    private var isInside = false
    nonisolated(unsafe) private var globalMonitor: Any?
    nonisolated(unsafe) private var localMonitor: Any?
    private var measureTask: Task<Void, Never>?

    init(configuredWidth: Double = 220, onChange: @escaping @MainActor (Bool) -> Void) {
        self.configuredWidth = Self.clamp(CGFloat(configuredWidth))
        self.onChange = onChange
    }

    var effectiveWidth: CGFloat {
        Self.clamp(measuredWidth ?? configuredWidth)
    }

    func updateConfiguredWidth(_ width: Double) {
        configuredWidth = Self.clamp(CGFloat(width))
        evaluate(location: NSEvent.mouseLocation)
    }

    func start() {
        guard globalMonitor == nil, localMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            Task { @MainActor in
                self?.evaluate(location: location)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            let location = NSEvent.mouseLocation
            Task { @MainActor in
                self?.evaluate(location: location)
            }
            return event
        }
        refreshClockWidth()
        evaluate(location: NSEvent.mouseLocation)
    }

    func stop() {
        measureTask?.cancel()
        measureTask = nil
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        if isInside {
            isInside = false
            onChange(false)
        }
    }

    func refreshClockWidth() {
        measureTask?.cancel()
        measureTask = Task { [weak self] in
            let clockFrame = await MenuBarInventory.measureClockFrame()
            guard !Task.isCancelled, let self else { return }
            if let clockFrame {
                self.measuredWidth = Self.clamp(clockFrame.width + Self.clockMargin)
            }
            self.evaluate(location: NSEvent.mouseLocation)
        }
    }

    private func evaluate(location: CGPoint) {
        let width = effectiveWidth
        let nowInside = NSScreen.screens.contains { screen in
            let frame = screen.frame
            let visible = screen.visibleFrame
            let barHeight = max(28, frame.maxY - visible.maxY)
            let minY = frame.maxY - barHeight
            let maxY = frame.maxY + 2
            let minX = frame.maxX - width
            let maxX = frame.maxX + 2
            return location.x >= minX && location.x <= maxX && location.y >= minY && location.y <= maxY
        }

        if nowInside != isInside {
            isInside = nowInside
            onChange(nowInside)
        }
    }

    private static func clamp(_ value: CGFloat) -> CGFloat {
        min(maxZoneWidth, max(minZoneWidth, value))
    }

    deinit {
        measureTask?.cancel()
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}
