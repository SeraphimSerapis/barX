import BarXCore
import Carbon.HIToolbox
import Foundation

/// Lightweight Carbon global hotkey wrapper. Requires no Input Monitoring permission.
@MainActor
final class GlobalHotKey {
    enum Action: UInt32 {
        case toggle = 1
        case search = 2
    }

    private static let signature: OSType = 0x4241_5258 // 'BARX'
    private static var activeHandlers: [ObjectIdentifier: @MainActor (Action) -> Void] = [:]
    private static var installedEventHandler: EventHandlerRef?
    private static var handlerInstalled = false
    private static var nextTokenID: UInt32 = 1

    private let tokenID: UInt32
    private var toggleRef: EventHotKeyRef?
    private var searchRef: EventHotKeyRef?
    private(set) var toggleRegistered = false
    private(set) var searchRegistered = false
    nonisolated(unsafe) private var registeredRefs: [UInt32: EventHotKeyRef] = [:]
    private let onAction: @MainActor (Action) -> Void

    private static var idToAction: [UInt32: (ObjectIdentifier, Action)] = [:]

    init(
        toggle: HotKeySpec,
        search: HotKeySpec,
        onAction: @escaping @MainActor (Action) -> Void
    ) {
        self.tokenID = Self.nextTokenID
        Self.nextTokenID &+= 1
        self.onAction = onAction
        Self.activeHandlers[ObjectIdentifier(self)] = onAction
        Self.installHandlerIfNeeded()
        update(toggle: toggle, search: search)
    }

    func update(toggle: HotKeySpec, search: HotKeySpec) {
        unregisterAll()
        register(spec: toggle, action: .toggle, slotOffset: 0)
        register(spec: search, action: .search, slotOffset: 1)
    }

    func stop() {
        unregisterAll()
        Self.activeHandlers.removeValue(forKey: ObjectIdentifier(self))
    }

    private func register(spec: HotKeySpec, action: Action, slotOffset: UInt32) {
        guard Self.handlerInstalled else { return }
        let hotKeyNumericID = tokenID &* 10 &+ slotOffset
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: hotKeyNumericID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            spec.keyCode,
            spec.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else { return }
        registeredRefs[hotKeyNumericID] = ref
        Self.idToAction[hotKeyNumericID] = (ObjectIdentifier(self), action)
        switch action {
        case .toggle:
            toggleRef = ref
            toggleRegistered = true
        case .search:
            searchRef = ref
            searchRegistered = true
        }
    }

    private func unregisterAll() {
        for (numericID, ref) in registeredRefs {
            UnregisterEventHotKey(ref)
            Self.idToAction.removeValue(forKey: numericID)
        }
        registeredRefs.removeAll()
        toggleRef = nil
        searchRef = nil
        toggleRegistered = false
        searchRegistered = false
    }

    private static func installHandlerIfNeeded() {
        guard installedEventHandler == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalHotKey.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let numericID = hotKeyID.id
            Task { @MainActor in
                guard let (ownerID, action) = GlobalHotKey.idToAction[numericID],
                      let handler = GlobalHotKey.activeHandlers[ownerID]
                else { return }
                handler(action)
            }
            return noErr
        }
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &installedEventHandler
        )
        handlerInstalled = (status == noErr)
    }

    deinit {
        let refs = Array(registeredRefs.values)
        let numericIDs = Array(registeredRefs.keys)
        let ownerID = ObjectIdentifier(self)
        for ref in refs {
            UnregisterEventHotKey(ref)
        }
        Task { @MainActor in
            for numericID in numericIDs {
                GlobalHotKey.idToAction.removeValue(forKey: numericID)
            }
            GlobalHotKey.activeHandlers.removeValue(forKey: ownerID)
        }
    }
}
