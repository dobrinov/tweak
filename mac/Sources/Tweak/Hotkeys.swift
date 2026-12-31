import AppKit
import Carbon.HIToolbox

/// A global keyboard shortcut. Stored as a Carbon key code plus Cocoa modifier flags.
struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt  // NSEvent.ModifierFlags raw value (only ⌘⌥⌃⇧)

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        return m
    }

    var display: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + Shortcut.keyName(keyCode)
    }

    static func from(event: NSEvent) -> Shortcut? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // A global shortcut needs ⌘, ⌥ or ⌃, or it would swallow ordinary typing.
        guard !mods.intersection([.command, .option, .control]).isEmpty else { return nil }
        return Shortcut(keyCode: UInt32(event.keyCode), modifiers: mods.rawValue)
    }

    static func keyName(_ code: UInt32) -> String {
        let names: [Int: String] = [
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
            kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
            kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
            kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
            kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
            kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_Space: "Space", kVK_Return: "↵", kVK_Tab: "⇥", kVK_ANSI_Slash: "/", kVK_ANSI_Period: ".",
            kVK_ANSI_Comma: ",", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_LeftBracket: "[",
            kVK_ANSI_RightBracket: "]", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_Grave: "`",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
            kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        ]
        return names[Int(code)] ?? "#\(code)"
    }
}

enum Action: String, CaseIterable, Codable {
    case comment, ask, screenshot, record, repeatArea, demo

    var title: String {
        switch self {
        case .comment: return "Point and comment"
        case .ask: return "Ask about something"
        case .screenshot: return "Screenshot"
        case .record: return "Record GIF · start / stop"
        case .repeatArea: return "Screenshot the last area again"
        case .demo: return "Record a demo · start / finish"
        }
    }

    var detail: String {
        switch self {
        case .comment: return "Pick something on screen and tell the agent what to change"
        case .ask: return "Same, but the agent only answers: “which component is this?”"
        case .screenshot: return "Area, window, element or whole screen"
        case .record: return "Press again to stop"
        case .repeatArea: return "Same region, no dragging: handy for before and after"
        case .demo: return "Click through your app, or tell Claude what to show; you get a clickable prototype"
        }
    }

    var defaultShortcut: Shortcut {
        let mods = NSEvent.ModifierFlags([.option, .shift]).rawValue
        switch self {
        case .comment: return Shortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: mods)
        case .ask: return Shortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: mods)
        case .screenshot: return Shortcut(keyCode: UInt32(kVK_ANSI_S), modifiers: mods)
        case .record: return Shortcut(keyCode: UInt32(kVK_ANSI_G), modifiers: mods)
        case .repeatArea: return Shortcut(keyCode: UInt32(kVK_ANSI_R), modifiers: mods)
        case .demo: return Shortcut(keyCode: UInt32(kVK_ANSI_D), modifiers: mods)
        }
    }
}

/// Registers the shortcuts with Carbon's RegisterEventHotKey: global, and no permission needed.
final class Hotkeys {
    static let shared = Hotkeys()
    var handler: ((Action) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var installed = false

    func shortcut(for action: Action) -> Shortcut? {
        let key = "shortcut.\(action.rawValue)"
        if let data = UserDefaults.standard.data(forKey: key) {
            return try? JSONDecoder().decode(Shortcut?.self, from: data)
        }
        return action.defaultShortcut
    }

    func set(_ shortcut: Shortcut?, for action: Action) {
        let data = try? JSONEncoder().encode(shortcut)
        UserDefaults.standard.set(data, forKey: "shortcut.\(action.rawValue)")
        register()
    }

    func register() {
        installHandler()
        for ref in refs { UnregisterEventHotKey(ref) }
        refs = []
        for (i, action) in Action.allCases.enumerated() {
            guard let s = shortcut(for: action) else { continue }
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x5457_4B21), id: UInt32(i))  // 'TWK!'
            if RegisterEventHotKey(s.keyCode, s.carbonModifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs.append(ref)
            } else {
                NSLog("Tweak: could not register \(s.display) for \(action.rawValue) (taken by another app?)")
            }
        }
    }

    /// Turns the shortcuts off while the user records a new one in Settings.
    func pause() {
        for ref in refs { UnregisterEventHotKey(ref) }
        refs = []
    }

    private func installHandler() {
        if installed { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let actions = Action.allCases
            if Int(id.id) < actions.count {
                let action = actions[Int(id.id)]
                DispatchQueue.main.async { Hotkeys.shared.handler?(action) }
            }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
