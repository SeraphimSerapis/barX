import BarXCore
import Foundation
import MenuBarPrivate
import os

/// Swift face of the private allow-list and Protection Override bridges in `MenuBarPrivate`.
enum MenuBarAllowList {
    static var isAvailable: Bool { BXMenuBarAllowListIsAvailable() }

    /// Keeps a menu bar restriction alive until invalidated or deallocated.
    final class Token: Sendable {
        private let raw: UncheckedBox
        private let state = OSAllocatedUnfairLock(initialState: true)

        fileprivate init(raw: Any) {
            self.raw = UncheckedBox(value: raw)
        }

        var isValid: Bool {
            state.withLock { $0 }
        }

        func invalidate() {
            let shouldInvalidate = state.withLock { valid -> Bool in
                guard valid else { return false }
                valid = false
                return true
            }
            guard shouldInvalidate else { return }
            BXMenuBarAllowListInvalidate(raw.value)
        }

        deinit {
            invalidate()
        }
    }

    private final class UncheckedBox: @unchecked Sendable {
        let value: Any

        init(value: Any) {
            self.value = value
        }
    }

    static func activate(
        allowing bundleIDs: [String],
        systemItems: [Int] = SystemItemID.allIDs
    ) async throws -> Token {
        let itemNumbers = systemItems.map(NSNumber.init(value:))
        return try await withCheckedThrowingContinuation { continuation in
            BXMenuBarAllowListActivateWithSystemItems(itemNumbers, bundleIDs) { raw, error in
                if let raw {
                    continuation.resume(returning: Token(raw: raw))
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.featureUnsupported))
                }
            }
        }
    }
}

/// Runtime bridge to private Accessibility Live Activity helpers and Darwin notifications.
enum ProtectionOverrideBridge {
    static var isAvailable: Bool {
        BXProtectionOverrideIsAvailable()
    }

    static func isLiveActivityHidden(clientID: String) -> Bool {
        BXProtectionOverrideIsLiveActivityHidden(clientID)
    }

    @discardableResult
    static func setLiveActivityHidden(clientID: String, hidden: Bool) -> Bool {
        BXProtectionOverrideSetLiveActivityHidden(clientID, hidden)
    }

    static func postDarwinNotification(_ name: String) {
        BXPostDarwinNotification(name)
    }
}
