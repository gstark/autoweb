import Foundation

/// Key names as Playwright writes them, mapped to what CDP's Input.dispatchKeyEvent needs: the DOM `key` and `code`,
/// the Windows virtual key code Chrome reads, and the text a key types. US layout.
public enum Keys {
    public struct Key: Equatable, Sendable {
        public let key: String
        public let code: String
        public let keyCode: Int
        public let text: String?
        public var shifted = false
        public var location = 0
        public var modifierBit = 0
    }

    // CDP's modifier bits.
    public static let alt = 1, control = 2, meta = 4, shift = 8

    private static let modifierKeys: [String: Key] = {
        let shiftKey = Key(key: "Shift", code: "ShiftLeft", keyCode: 16, text: nil, location: 1, modifierBit: shift)
        let controlKey = Key(key: "Control", code: "ControlLeft", keyCode: 17, text: nil, location: 1, modifierBit: control)
        let altKey = Key(key: "Alt", code: "AltLeft", keyCode: 18, text: nil, location: 1, modifierBit: alt)
        let metaKey = Key(key: "Meta", code: "MetaLeft", keyCode: 91, text: nil, location: 1, modifierBit: meta)
        return ["shift": shiftKey, "control": controlKey, "ctrl": controlKey, "alt": altKey, "option": altKey,
                "meta": metaKey, "command": metaKey, "cmd": metaKey]
    }()

    private static let named: [String: Key] = {
        var keys: [String: Key] = [
            "enter": Key(key: "Enter", code: "Enter", keyCode: 13, text: "\r"),
            "return": Key(key: "Enter", code: "Enter", keyCode: 13, text: "\r"),
            "tab": Key(key: "Tab", code: "Tab", keyCode: 9, text: nil),
            "backspace": Key(key: "Backspace", code: "Backspace", keyCode: 8, text: nil),
            "escape": Key(key: "Escape", code: "Escape", keyCode: 27, text: nil),
            "esc": Key(key: "Escape", code: "Escape", keyCode: 27, text: nil),
            "delete": Key(key: "Delete", code: "Delete", keyCode: 46, text: nil),
            "insert": Key(key: "Insert", code: "Insert", keyCode: 45, text: nil),
            "space": Key(key: " ", code: "Space", keyCode: 32, text: " "),
            "arrowleft": Key(key: "ArrowLeft", code: "ArrowLeft", keyCode: 37, text: nil),
            "arrowup": Key(key: "ArrowUp", code: "ArrowUp", keyCode: 38, text: nil),
            "arrowright": Key(key: "ArrowRight", code: "ArrowRight", keyCode: 39, text: nil),
            "arrowdown": Key(key: "ArrowDown", code: "ArrowDown", keyCode: 40, text: nil),
            "home": Key(key: "Home", code: "Home", keyCode: 36, text: nil),
            "end": Key(key: "End", code: "End", keyCode: 35, text: nil),
            "pageup": Key(key: "PageUp", code: "PageUp", keyCode: 33, text: nil),
            "pagedown": Key(key: "PageDown", code: "PageDown", keyCode: 34, text: nil),
        ]
        for n in 1...12 { keys["f\(n)"] = Key(key: "F\(n)", code: "F\(n)", keyCode: 111 + n, text: nil) }
        return keys
    }()

    /// Unshifted punctuation: its `code` and Windows key code.
    private static let punctuation: [Character: (code: String, keyCode: Int)] = [
        "-": ("Minus", 189), "=": ("Equal", 187), "[": ("BracketLeft", 219), "]": ("BracketRight", 221), "\\": ("Backslash", 220),
        ";": ("Semicolon", 186), "'": ("Quote", 222), ",": ("Comma", 188), ".": ("Period", 190), "/": ("Slash", 191), "`": ("Backquote", 192),
    ]
    /// Each shifted character and the key that makes it.
    private static let shiftedFrom: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    /// The key that types `char` on a US keyboard; nil when none does.
    public static func forCharacter(_ char: Character) -> Key? {
        let text = String(char)
        if char == "\n" || char == "\r" { return named["enter"] }
        if char == "\t" { return named["tab"] }
        if char == " " { return named["space"] }
        guard char.isASCII else { return nil }
        // A letter's Windows key code is its capital's ASCII code; a digit's is its own.
        if char.isLetter, let upper = char.uppercased().first, let code = upper.asciiValue {
            return Key(key: text, code: "Key\(upper)", keyCode: Int(code), text: text, shifted: char.isUppercase)
        }
        if char.isNumber, let code = char.asciiValue {
            return Key(key: text, code: "Digit\(text)", keyCode: Int(code), text: text)
        }
        if let (code, keyCode) = punctuation[char] { return Key(key: text, code: code, keyCode: keyCode, text: text) }
        if let base = shiftedFrom[char], let key = forCharacter(base) {
            return Key(key: text, code: key.code, keyCode: key.keyCode, text: text, shifted: true)
        }
        return nil
    }

    /// "Shift+Tab" as its modifier keys and its key. A lone modifier ("Shift") is the key itself.
    public static func parse(_ chord: String) throws -> (modifiers: [Key], key: Key) {
        var parts = chord.components(separatedBy: "+")
        // "+" itself, or a chord ending in "+", leaves an empty last part.
        if chord.hasSuffix("+"), parts.count >= 2 { parts.removeLast(2); parts.append("+") }
        guard let name = parts.popLast(), !name.isEmpty else { throw Failure("empty key; use a key name such as Enter, or a chord such as Meta+a") }
        let modifiers = try parts.map { part -> Key in
            guard let key = modifierKeys[part.lowercased()] else { throw Failure("unknown modifier \(part); use Shift, Control, Alt or Meta") }
            return key
        }
        if let key = modifierKeys[name.lowercased()] ?? named[name.lowercased()] { return (modifiers, key) }
        var single = name
        // KeyboardEvent.code names: KeyW is w, Digit1 is 1.
        if let match = name.wholeMatch(of: #/Key([A-Za-z])|Digit([0-9])/#), let letter = match.1 ?? match.2 {
            single = letter.lowercased()
        }
        guard single.count == 1, let char = single.first, let key = forCharacter(char) else {
            throw Failure("unknown key \(name); use a character or a name such as Enter, Tab, Escape, Backspace, ArrowDown, PageUp or F5")
        }
        return (modifiers, key)
    }

    /// The editing commands that would reach the Mac's clipboard.
    public static let clipboardCommands: Set<String> = ["copy", "cut", "paste"]

    /// Chrome on macOS runs editing shortcuts as editor commands, not from the key itself, so Meta+a must name
    /// selectAll for the field to select its text.
    public static func commands(_ key: Key, modifiers: Int) -> [String] {
        guard modifiers & meta != 0, modifiers & (control | alt) == 0 else { return [] }
        switch (key.code, modifiers & shift != 0) {
        case ("KeyA", false): return ["selectAll"]
        case ("KeyC", false): return ["copy"]
        case ("KeyX", false): return ["cut"]
        case ("KeyV", false): return ["paste"]
        case ("KeyZ", false): return ["undo"]
        case ("KeyZ", true): return ["redo"]
        case ("ArrowLeft", false): return ["moveToBeginningOfLine"]
        case ("ArrowRight", false): return ["moveToEndOfLine"]
        case ("Backspace", false): return ["deleteToBeginningOfLine"]
        default: return []
        }
    }
}
