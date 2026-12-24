import AppKit
import Foundation

/// Monitors pointer entry into the trailing Clock/Notification Center strip of any display's menu bar.
/// Emits state changes only on enter/exit transitions.
@MainActor
final class ClockZoneMonitor {
    private static let minZoneWidth: CGFloat = 140
    private static let maxZoneWidth: CGFloat = 360
    private static let clockMargin: CGFloat = 30

    private struct ZoneBand {
        let minX: CGFloat
        let maxX: CGFloat
        let minY: CGFloat
        let maxY: CGFloat

        func contains(_ point: CGPoint) -> Bool {
            point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
        }
    }

    private let onChange: @MainActor (Bool) -> Void
    private var configuredWidth: CGFloat
    private var measuredWidth: CGFloat?
    private var cachedBands: [ZoneBand] = []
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
        rebuildBands()
        evaluate(location: NSEvent.mouseLocation)
    }

    func start() {
        guard globalMonitor == nil, localMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluate(location: NSEvent.mouseLocation)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.evaluate(location: NSEvent.mouseLocation)
            }
            return event
        }
        rebuildBands()
        refreshClockWidth()
        evaluate(location: NSEvent.mouseLocation)
    }

    func stop() {
        measureTask?.cancel()
        measureTask = nil
        cachedBands.removeAll()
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
        rebuildBands()
        measureTask?.cancel()
        measureTask = Task { [weak self] in
            let clockFrame = await MenuBarInventory.measureClockFrame()
            guard !Task.isCancelled, let self else { return }
            if let clockFrame {
                self.measuredWidth = Self.clamp(clockFrame.width + Self.clockMargin)
                self.rebuildBands()
            }
            self.evaluate(location: NSEvent.mouseLocation)
        }
    }

    private func rebuildBands() {
        let width = effectiveWidth
        cachedBands = NSScreen.screens.map { screen in
            let frame = screen.frame
            let visible = screen.visibleFrame
            let barHeight = max(28, frame.maxY - visible.maxY)
            return ZoneBand(
                minX: frame.maxX - width,
                maxX: frame.maxX + 2,
                minY: frame.maxY - barHeight,
                maxY: frame.maxY + 2
            )
        }
    }

    private func evaluate(location: CGPoint) {
        if cachedBands.isEmpty {
            rebuildBands()
        }
        let nowInside = cachedBands.contains { $0.contains(location) }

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
