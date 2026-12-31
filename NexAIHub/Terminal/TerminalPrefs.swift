import SwiftUI
import UIKit

/// The 16 colours programs ask for by number, and the ones around them.
struct TerminalTheme: Identifiable, Hashable {
    var id: String
    var name: String
    var background: UInt32
    var foreground: UInt32
    var cursor: UInt32
    var selection: UInt32
    /// black, red, green, yellow, blue, magenta, cyan, white; then bright.
    var colors: [UInt32]

    var isLight: Bool { Self.brightness(background) > 0.5 }
    static func brightness(_ hex: UInt32) -> Double {
        let (r, g, b) = (Double(hex >> 16 & 255), Double(hex >> 8 & 255), Double(hex & 255))
        return (0.299 * r + 0.587 * g + 0.114 * b) / 255
    }

    static let basalt = TerminalTheme(
        id: "basalt", name: "Basalt", background: 0x0C0E11, foreground: 0xE6E3DD, cursor: 0xFF7A3D, selection: 0x3A4250,
        colors: [0x22262D, 0xFF7A75, 0x5BD6A0, 0xF5B84B, 0x6CB6FF, 0xC9A0FF, 0x62D6E8, 0xC9C5BD,
                 0x6B7280, 0xFF9F9B, 0x8BE8BF, 0xFFD27F, 0x9BD0FF, 0xDDC2FF, 0x95E8F4, 0xFFFFFF])
    static let all: [TerminalTheme] = [
        basalt,
        TerminalTheme(id: "windows", name: "Windows Terminal", background: 0x0C0C0C, foreground: 0xCCCCCC, cursor: 0xFFFFFF, selection: 0x3A3D41,
                      colors: [0x0C0C0C, 0xC50F1F, 0x13A10E, 0xC19C00, 0x0037DA, 0x881798, 0x3A96DD, 0xCCCCCC,
                               0x767676, 0xE74856, 0x16C60C, 0xF9F1A5, 0x3B78FF, 0xB4009E, 0x61D6D6, 0xF2F2F2]),
        TerminalTheme(id: "powershell", name: "PowerShell blue", background: 0x012456, foreground: 0xEEEDF0, cursor: 0xFEDBA9, selection: 0x2C4F86,
                      colors: [0x0C0C0C, 0xE74856, 0x16C60C, 0xF9F1A5, 0x3B78FF, 0xC678DD, 0x61D6D6, 0xCCCCCC,
                               0x8A8A8A, 0xFF6B7A, 0x4AE840, 0xFFF7B8, 0x78A5FF, 0xE09CF0, 0x8CEBEB, 0xFFFFFF]),
        TerminalTheme(id: "onedark", name: "One Half Dark", background: 0x282C34, foreground: 0xDCDFE4, cursor: 0xA3B3CC, selection: 0x474E5D,
                      colors: [0x282C34, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xDCDFE4,
                               0x5A6374, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xFFFFFF]),
        TerminalTheme(id: "solarized", name: "Solarized Dark", background: 0x002B36, foreground: 0x93A1A1, cursor: 0x93A1A1, selection: 0x0F4B5A,
                      colors: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                               0x586E75, 0xCB4B16, 0x9DB51A, 0xD6A520, 0x5BAEE6, 0x6C71C4, 0x4FC1B8, 0xFDF6E3]),
        TerminalTheme(id: "gruvbox", name: "Gruvbox", background: 0x282828, foreground: 0xEBDBB2, cursor: 0xEBDBB2, selection: 0x504945,
                      colors: [0x282828, 0xCC241D, 0x98971A, 0xD79921, 0x458588, 0xB16286, 0x689D6A, 0xA89984,
                               0x928374, 0xFB4934, 0xB8BB26, 0xFABD2F, 0x83A598, 0xD3869B, 0x8EC07C, 0xEBDBB2]),
        TerminalTheme(id: "contrast", name: "High contrast", background: 0x000000, foreground: 0xFFFFFF, cursor: 0xFFFF00, selection: 0x0050B0,
                      colors: [0x000000, 0xFF5555, 0x55FF55, 0xFFFF55, 0x7AA2FF, 0xFF77FF, 0x55FFFF, 0xE5E5E5,
                               0x9A9A9A, 0xFF8888, 0x88FF88, 0xFFFF99, 0xA5C0FF, 0xFFA5FF, 0x99FFFF, 0xFFFFFF]),
        TerminalTheme(id: "paper", name: "Paper (light)", background: 0xF7F5F0, foreground: 0x24272B, cursor: 0xC2410C, selection: 0xD5DBE6,
                      colors: [0x24272B, 0xBE2D2D, 0x0F7B52, 0x8F5A06, 0x1F5FBF, 0x8B3FA8, 0x0E7490, 0x6B6F76,
                               0x565B63, 0xD14343, 0x14925F, 0xA86C0A, 0x2F74DC, 0xA355C2, 0x108AAB, 0x24272B]),
    ]

    /// One of the 256 colours.
    func color(_ number: Int) -> UInt32 {
        if number < 16 { return colors[max(0, number)] }
        if number < 232 {
            let n = number - 16
            func part(_ v: Int) -> UInt32 { v == 0 ? 0 : UInt32(55 + v * 40) }
            return part(n / 36) << 16 | part(n / 6 % 6) << 8 | part(n % 6)
        }
        let gray = UInt32(8 + (min(number, 255) - 232) * 10)
        return gray << 16 | gray << 8 | gray
    }
}

/// A key above the keyboard.
struct TerminalBarKey: Identifiable, Hashable {
    enum Action: Hashable {
        case key(TerminalKey, Int)
        case control, alt
        case paste, snippets, keyboard
    }
    var id: String
    var label: String
    var symbol: String?
    var name: String
    var action: Action
    /// Goes on while it is held.
    var repeats = false

    private static func ctrl(_ letter: String, _ name: String) -> TerminalBarKey {
        TerminalBarKey(id: "ctrl-\(letter)", label: "^\(letter.uppercased())", name: name, action: .key(.text(letter), KeyModifiers.control.rawValue))
    }
    private static func sign(_ text: String, _ name: String) -> TerminalBarKey {
        TerminalBarKey(id: "sign-\(text)", label: text, name: name, action: .key(.text(text), 0))
    }
    static let all: [TerminalBarKey] = [
        TerminalBarKey(id: "esc", label: "esc", name: "Escape", action: .key(.escape, 0)),
        TerminalBarKey(id: "tab", label: "tab", name: "Tab, completes names", action: .key(.tab, 0)),
        TerminalBarKey(id: "ctrl", label: "ctrl", name: "Control, for the next key", action: .control),
        TerminalBarKey(id: "alt", label: "alt", name: "Alt, for the next key", action: .alt),
        TerminalBarKey(id: "up", label: "↑", symbol: "arrow.up", name: "Up, the last command", action: .key(.up, 0), repeats: true),
        TerminalBarKey(id: "down", label: "↓", symbol: "arrow.down", name: "Down", action: .key(.down, 0), repeats: true),
        TerminalBarKey(id: "left", label: "←", symbol: "arrow.left", name: "Left", action: .key(.left, 0), repeats: true),
        TerminalBarKey(id: "right", label: "→", symbol: "arrow.right", name: "Right", action: .key(.right, 0), repeats: true),
        ctrl("c", "Stop the command"),
        TerminalBarKey(id: "paste", label: "paste", symbol: "doc.on.clipboard", name: "Paste", action: .paste),
        TerminalBarKey(id: "snippets", label: "saved", symbol: "text.badge.star", name: "Saved commands and history", action: .snippets),
        sign("|", "Pipe"), sign("/", "Slash"), sign("\\", "Backslash"), sign("-", "Minus"), sign("~", "Tilde"),
        sign("$", "Dollar"), sign("*", "Star"), sign("\"", "Quote"), sign("'", "Single quote"), sign("`", "Backtick"),
        sign("&", "And"), sign(">", "Greater"), sign("<", "Less"), sign("{", "Brace"), sign("}", "Closing brace"),
        sign("[", "Bracket"), sign("]", "Closing bracket"), sign("_", "Underscore"), sign("=", "Equals"), sign(":", "Colon"),
        TerminalBarKey(id: "home", label: "home", name: "Start of the line", action: .key(.home, 0)),
        TerminalBarKey(id: "end", label: "end", name: "End of the line", action: .key(.end, 0)),
        TerminalBarKey(id: "pgup", label: "pg↑", name: "Page up", action: .key(.pageUp, 0), repeats: true),
        TerminalBarKey(id: "pgdn", label: "pg↓", name: "Page down", action: .key(.pageDown, 0), repeats: true),
        TerminalBarKey(id: "del", label: "del", name: "Delete forward", action: .key(.delete, 0), repeats: true),
        TerminalBarKey(id: "ins", label: "ins", name: "Insert", action: .key(.insert, 0)),
        TerminalBarKey(id: "shift-tab", label: "⇧tab", name: "Shift and Tab", action: .key(.tab, KeyModifiers.shift.rawValue)),
        TerminalBarKey(id: "ctrl-left", label: "^←", name: "One word left", action: .key(.left, KeyModifiers.control.rawValue), repeats: true),
        TerminalBarKey(id: "ctrl-right", label: "^→", name: "One word right", action: .key(.right, KeyModifiers.control.rawValue), repeats: true),
        ctrl("d", "End of input"), ctrl("z", "Pause the program"), ctrl("l", "Clear the screen"), ctrl("r", "Search the history"),
        ctrl("a", "Select all, start of the line"), ctrl("e", "End of the line"), ctrl("u", "Delete the line"), ctrl("w", "Delete a word"),
        ctrl("k", "Delete to the end"), ctrl("x", "Control X"), ctrl("o", "Control O"), ctrl("s", "Control S"), ctrl("b", "Control B"),
    ] + (1...12).map { TerminalBarKey(id: "f\($0)", label: "F\($0)", name: "F\($0)", action: .key(.function($0), 0)) }

    static let standard = ["esc", "tab", "ctrl", "alt", "up", "down", "left", "right", "ctrl-c", "paste", "snippets",
                           "sign-|", "sign-/", "sign-\\", "sign--", "sign-~", "home", "end", "pgup", "pgdn", "ctrl-d", "ctrl-l", "ctrl-r"]
}

/// How the terminals look and behave on this device.
@MainActor
final class TerminalPrefs: ObservableObject {
    enum Bell: String, CaseIterable { case off = "Off", haptic = "Tap", flash = "Flash", both = "Tap and flash" }
    enum Cursor: String, CaseIterable { case program = "As the program wants", block = "Block", bar = "Bar", underline = "Underline" }
    enum Face: String, CaseIterable { case sf = "SF Mono", menlo = "Menlo", courier = "Courier New" }

    static let sizes: ClosedRange<Double> = 6...26
    private let defaults: UserDefaults
    private func set(_ value: Any?, _ key: String) { defaults.set(value, forKey: "terminal.\(key)") }

    @Published var themeID: String { didSet { set(themeID, "theme") } }
    @Published var fontSize: Double { didSet { set(fontSize, "fontSize") } }
    @Published var face: Face { didSet { set(face.rawValue, "face") } }
    @Published var spacing: Double { didSet { set(spacing, "spacing") } }
    /// 0 = as many as fit; else the letters get small enough for so many.
    @Published var columns: Int { didSet { set(columns, "columns") } }
    @Published var cursor: Cursor { didSet { set(cursor.rawValue, "cursor") } }
    @Published var blink: Bool { didSet { set(blink, "blink") } }
    @Published var bell: Bell { didSet { set(bell.rawValue, "bell") } }
    @Published var history: Int { didSet { set(history, "history") } }
    @Published var stayAwake: Bool { didSet { set(stayAwake, "stayAwake") } }
    @Published var askBeforePaste: Bool { didSet { set(askBeforePaste, "askBeforePaste") } }
    @Published var copyOnSelect: Bool { didSet { set(copyOnSelect, "copyOnSelect") } }
    @Published var optionIsAlt: Bool { didSet { set(optionIsAlt, "optionIsAlt") } }
    @Published var inputLine: Bool { didSet { set(inputLine, "inputLine") } }
    @Published var programsMayCopy: Bool { didSet { set(programsMayCopy, "programsMayCopy") } }
    @Published var boldIsBright: Bool { didSet { set(boldIsBright, "boldIsBright") } }
    @Published var showResults: Bool { didSet { set(showResults, "showResults") } }
    @Published var keyClicks: Bool { didSet { set(keyClicks, "keyClicks") } }
    @Published var keys: [String] { didSet { set(keys, "keys") } }
    @Published var shell: String { didSet { set(shell, "shell") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func value<T>(_ key: String, _ otherwise: T) -> T { defaults.object(forKey: "terminal.\(key)") as? T ?? otherwise }
        themeID = value("theme", "basalt")
        fontSize = min(max(value("fontSize", 12.0), Self.sizes.lowerBound), Self.sizes.upperBound)
        face = Face(rawValue: value("face", "")) ?? .sf
        spacing = value("spacing", 1.0)
        columns = value("columns", 0)
        cursor = Cursor(rawValue: value("cursor", "")) ?? .program
        blink = value("blink", true)
        bell = Bell(rawValue: value("bell", "")) ?? .haptic
        history = value("history", 10_000)
        stayAwake = value("stayAwake", true)
        askBeforePaste = value("askBeforePaste", true)
        copyOnSelect = value("copyOnSelect", false)
        optionIsAlt = value("optionIsAlt", false)
        inputLine = value("inputLine", false)
        programsMayCopy = value("programsMayCopy", true)
        boldIsBright = value("boldIsBright", false)
        showResults = value("showResults", true)
        keyClicks = value("keyClicks", false)
        keys = value("keys", TerminalBarKey.standard)
        shell = value("shell", "")
    }

    var theme: TerminalTheme { TerminalTheme.all.first { $0.id == themeID } ?? .basalt }
    var barKeys: [TerminalBarKey] { keys.compactMap { id in TerminalBarKey.all.first { $0.id == id } } }

    func font(size: Double, bold: Bool = false, italic: Bool = false) -> UIFont {
        let base: UIFont
        switch face {
        case .sf: base = .monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
        case .menlo: base = UIFont(name: bold ? "Menlo-Bold" : "Menlo-Regular", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        case .courier: base = UIFont(name: bold ? "CourierNewPS-BoldMT" : "CourierNewPSMT", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        }
        guard italic, let slanted = base.fontDescriptor.withSymbolicTraits(bold ? [.traitItalic, .traitBold, .traitMonoSpace] : [.traitItalic, .traitMonoSpace]) else { return base }
        return UIFont(descriptor: slanted, size: size)
    }
    /// Width and height of one letter's place.
    func cell(size: Double) -> CGSize {
        let font = font(size: size)
        let width = ("W" as NSString).size(withAttributes: [.font: font]).width
        return CGSize(width: width, height: ceil((font.ascender - font.descender + font.leading) * spacing))
    }
    /// The size in use for a view of this width.
    func size(for width: CGFloat) -> Double {
        guard columns > 0, width > 0 else { return fontSize }
        let one = cell(size: 100).width / 100
        return min(max(Double(width) / Double(columns) / Double(one), 3), 40)
    }
}
