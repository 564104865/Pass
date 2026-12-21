import Carbon

// Register a single key combination without monitoring keyboard input.
final class DashboardShortcut {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: (() -> Void)?
    var enabled: Bool { hotKey != nil }

    func enable() -> Bool {
        if enabled { return true }
        let identifier = EventHotKeyID(signature: 0x50617373, id: 1)
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var value = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &value) == noErr,
                  value.signature == 0x50617373, value.id == 1 else { return OSStatus(eventNotHandledErr) }
            Unmanaged<DashboardShortcut>.fromOpaque(context).takeUnretainedValue().action?()
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { return false }
        let registered = RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey | optionKey | controlKey),
                                            identifier, GetApplicationEventTarget(), 0, &hotKey)
        if registered != noErr { disable() }
        return enabled
    }

    func disable() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
    }

    deinit { disable() }
}
