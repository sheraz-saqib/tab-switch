import AppKit
import Carbon.HIToolbox
import os

let log = Logger(subsystem: "com.sheraz.tabswitch", category: "keys")

// ponytail: ANSI keycodes; letter actions follow QWERTY positions on other layouts.
enum K {
    static let tab = 48, grave = 50, esc = 53, ret = 36, enter = 76, delete = 51
    static let left = 123, right = 124, down = 125, up = 126
    static let w = 13, m = 46, q = 12, h = 4, f = 3, s = 1
}

/// The switcher shortcut is a Carbon hot key: WindowServer delivers those even while another app holds
/// Secure Input (password fields, some terminals/Electron apps), which blinds every event tap.
/// The session event tap handles the keys inside an open switcher; modifier release is polled because
/// a blinded tap also misses flagsChanged.
final class HotKeys {
    private var tap: CFMachPort?
    private var hotKeys: [EventHotKeyRef] = []
    private var handlerInstalled = false
    private var releasePoll: Timer?
    private var lastTrigger = 0.0
    private let sw: Switcher

    init(_ sw: Switcher) { self.sw = sw }

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, event, refcon in
            Unmanaged<HotKeys>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        registerHotKeys()
        return true
    }

    /// (Re)binds modifier+Tab / modifier+` to the current prefs. Call again when prefs change.
    func registerHotKeys() {
        guard tap != nil else { return }
        if !handlerInstalled {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, me in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                Unmanaged<HotKeys>.fromOpaque(me!).takeUnretainedValue()
                    .trigger(back: id.id % 2 == 0, currentApp: id.id > 2, via: "hotkey")
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
            handlerInstalled = true
        }
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys = []
        let mod: Int = switch Prefs.modifierName { case "command": cmdKey; case "control": controlKey; default: optionKey }
        // id: 1 tab, 2 shift-tab, 3 grave, 4 shift-grave (odd = forward, > 2 = current app only)
        var keys = [(kVK_Tab, mod, 1), (kVK_Tab, mod | shiftKey, 2)]
        if Prefs.sameApp { keys += [(kVK_ANSI_Grave, mod, 3), (kVK_ANSI_Grave, mod | shiftKey, 4)] }
        for (code, mods, id) in keys {
            var ref: EventHotKeyRef?
            // Fails for ⌥-only combos on macOS 15+; the event tap still handles those (outside Secure Input).
            let err = RegisterEventHotKey(UInt32(code), UInt32(mods), EventHotKeyID(signature: 0x54425357, id: UInt32(id)),
                                          GetApplicationEventTarget(), 0, &ref)
            if err == noErr, let ref { hotKeys.append(ref) } else { log.error("RegisterEventHotKey \(id) failed: \(err)") }
        }
    }

    private func trigger(back: Bool, currentApp: Bool, via: String) {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTrigger = now }
        guard now - lastTrigger > 0.03 else { return } // the same press seen by both the hot key and the tap
        if sw.isOpen { sw.move(back ? -1 : 1); return }
        log.notice("open via \(via, privacy: .public)")
        sw.open(currentApp: currentApp)
        releasePoll?.invalidate()
        let t = Timer(timeInterval: 0.03, repeats: true) { [weak self] t in
            guard let self, self.sw.isOpen else { t.invalidate(); return }
            self.commitIfModifierUp()
        }
        RunLoop.main.add(t, forMode: .common)
        releasePoll = t
    }

    private func commitIfModifierUp() {
        guard sw.isOpen, !sw.sticky, !CGEventSource.flagsState(.combinedSessionState).contains(Prefs.modifier) else { return }
        sw.commit()
    }

    private func handle(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(e)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            log.error("event tap disabled by system (type \(type.rawValue)), re-enabling")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            commitIfModifierUp()
            return pass
        }
        let mod = Prefs.modifier
        let others = CGEventFlags([.maskCommand, .maskControl, .maskAlternate]).subtracting(mod)
        let held = e.flags.contains(mod)
        let code = Int(e.getIntegerValueField(.keyboardEventKeycode))

        switch type {
        case .flagsChanged:
            if sw.isOpen && !held && !sw.sticky { sw.commit() }
            return pass
        case .keyDown:
            let isTrigger = code == K.tab || (code == K.grave && Prefs.sameApp)
            if isTrigger && held && e.flags.intersection(others).isEmpty {
                trigger(back: e.flags.contains(.maskShift), currentApp: code == K.grave, via: "tap")
                return nil
            }
            guard sw.isOpen else { return pass }
            sw.key(code, e, modHeld: held)
            return nil
        case .keyUp:
            return sw.isOpen ? nil : pass
        default:
            return pass
        }
    }
}
