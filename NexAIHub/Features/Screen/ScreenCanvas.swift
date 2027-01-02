import SwiftUI
import UIKit

/// Draws the screen and turns touches into the mouse.
///
/// Finger on the picture: tap clicks there, hold and move drags, hold and let
/// go is a right click, one finger scrolls. Trackpad: the finger moves the
/// pointer, a tap clicks where it is, two fingers scroll. In both, two
/// fingers zoom. Held upright, the free space under the picture is a
/// trackpad, whatever is chosen.
struct ScreenCanvas: UIViewRepresentable {
    @ObservedObject var store: ScreenStore
    var trackpad: Bool
    var keys: ScreenKeys

    func makeUIView(context: Context) -> ScreenCanvasView {
        let view = ScreenCanvasView(store: store)
        keys.view = view
        return view
    }

    func updateUIView(_ view: ScreenCanvasView, context: Context) {
        view.trackpad = trackpad
        view.keys = keys
        view.refresh()
    }
}

/// The keys that are held for the next one, and the keyboard.
@MainActor
final class ScreenKeys: ObservableObject {
    @Published var held: Set<String> = []
    @Published var open = false
    weak var view: ScreenCanvasView?

    static let order = ["ctrl", "alt", "shift", "win"]

    func toggle() { open ? view?.resignFirstResponder() : view?.becomeFirstResponder() }

    func press(_ key: String, with more: [String] = [], on store: ScreenStore) {
        let with = Self.order.filter { held.contains($0) || more.contains($0) }
        store.send(.press(key, with))
        held = []
    }

    /// Text from the keyboard. With Ctrl or Alt held it is a shortcut.
    func type(_ text: String, on store: ScreenStore) {
        if text == "\n" { return press("enter", on: store) }
        if text == "\t" { return press("tab", on: store) }
        let letter = text.lowercased()
        if !held.subtracting(["shift"]).isEmpty, letter.count == 1, let c = letter.unicodeScalars.first,
           c.isASCII, CharacterSet.alphanumerics.contains(c) || "+-,.".unicodeScalars.contains(c) {
            return press(letter, on: store)
        }
        store.send(.type(held.contains("shift") ? text.uppercased() : text))
        held = []
    }
}

final class ScreenCanvasView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    private let store: ScreenStore
    weak var keys: ScreenKeys?
    var trackpad = false

    private let board = UIView()
    private let whole = UIImageView()
    private let detail = UIImageView()
    private let arrow = UIImageView(image: UIImage(systemName: "cursorarrow"))
    private var zoom: CGFloat = 1
    /// The middle of what is seen, from 0 to 1.
    private var middle = CGPoint(x: 0.5, y: 0.5)
    private var startZoom: CGFloat = 1
    private var last = CGPoint.zero
    private var dragging = false
    private var moved = false
    private var rest = CGPoint.zero
    /// The last touch came from a mouse or the iPad's trackpad.
    private var mouse = false
    /// The touch began on the free space below the picture.
    private var onPad = false
    private let pad = UILabel()
    private var asTrackpad: Bool { (trackpad || onPad) && !mouse }

    init(store: ScreenStore) {
        self.store = store
        super.init(frame: .zero)
        clipsToBounds = true
        isMultipleTouchEnabled = true
        for view in [whole, detail] {
            view.contentMode = .scaleToFill
            view.layer.minificationFilter = .trilinear
            board.addSubview(view)
        }
        pad.text = "Trackpad"
        pad.textAlignment = .center
        pad.font = .preferredFont(forTextStyle: .footnote)
        pad.textColor = UIColor(white: 1, alpha: 0.4)
        pad.backgroundColor = UIColor(white: 1, alpha: 0.06)
        pad.layer.cornerRadius = 22
        pad.layer.cornerCurve = .continuous
        pad.layer.borderWidth = 1
        pad.layer.borderColor = UIColor(white: 1, alpha: 0.12).cgColor
        pad.clipsToBounds = true
        addSubview(pad)
        addSubview(board)
        arrow.tintColor = .white
        arrow.layer.shadowOpacity = 0.9
        arrow.layer.shadowRadius = 1.5
        arrow.layer.shadowOffset = .zero
        addSubview(arrow)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped))
        twoTap.numberOfTouchesRequired = 2
        let click = UITapGestureRecognizer(target: self, action: #selector(mouseRight))
        click.buttonMaskRequired = .secondary
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.minimumPressDuration = 0.35
        let one = UIPanGestureRecognizer(target: self, action: #selector(oneFinger))
        one.maximumNumberOfTouches = 1
        let two = UIPanGestureRecognizer(target: self, action: #selector(twoFingers))
        two.minimumNumberOfTouches = 2
        two.maximumNumberOfTouches = 2
        two.allowedScrollTypesMask = .all
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered))
        for gesture in [tap, twoTap, click, hold, one, two, pinch, hover] as [UIGestureRecognizer] {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }
        isAccessibilityElement = true
        accessibilityLabel = "The laptop's screen"
        accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Drawing

    /// The whole screen as it would fill the view.
    private var fitted: CGSize {
        let size = store.size
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    func refresh() {
        if whole.image !== store.whole?.image { whole.image = store.whole?.image }
        if detail.image !== store.detail?.image { detail.image = store.detail?.image }
        place()
    }

    private func place() {
        let fit = fitted
        guard fit.width > 0 else { return }
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        func clamp(_ middle: CGFloat, _ size: CGFloat, _ view: CGFloat) -> CGFloat {
            guard size > view else { return 0.5 }
            let half = view / size / 2
            return min(1 - half, max(half, middle))
        }
        middle = CGPoint(x: clamp(middle.x, size.width, bounds.width), y: clamp(middle.y, size.height, bounds.height))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Upright the picture sits at the top, and what is left is the trackpad.
        let free = bounds.height - size.height
        let upright = bounds.height > bounds.width && free > 0
        board.frame = CGRect(x: bounds.midX - middle.x * size.width, y: upright ? 0 : bounds.midY - middle.y * size.height,
                             width: size.width, height: size.height)
        pad.isHidden = !upright || free < 90 || store.whole == nil
        pad.frame = CGRect(x: 10, y: size.height + 10, width: max(0, bounds.width - 20), height: max(0, free - 20))
        whole.frame = board.bounds
        if let part = store.detail?.part {
            detail.frame = CGRect(x: part.minX * size.width, y: part.minY * size.height,
                                  width: part.width * size.width, height: part.height * size.height)
        }
        if let pointer = store.pointer, store.whole != nil {
            arrow.isHidden = false
            arrow.frame = CGRect(x: board.frame.minX + pointer.x * size.width - 4, y: board.frame.minY + pointer.y * size.height - 2,
                                 width: 15, height: 20)
        } else {
            arrow.isHidden = true
        }
        CATransaction.commit()
        let seen = CGRect(x: max(0, -board.frame.minX / size.width), y: max(0, -board.frame.minY / size.height),
                          width: min(1, bounds.width / size.width), height: min(1, bounds.height / size.height))
        store.show(seen, points: min(bounds.width, size.width))
    }

    private func point(_ place: CGPoint) -> CGPoint {
        let frame = board.frame
        guard frame.width > 0 else { return .zero }
        return CGPoint(x: min(1, max(0, (place.x - frame.minX) / frame.width)),
                       y: min(1, max(0, (place.y - frame.minY) / frame.height)))
    }

    /// Zoomed in, the view follows the pointer.
    private func follow(_ pointer: CGPoint) {
        guard zoom > 1 else { return }
        let size = board.bounds.size
        let halfX = bounds.width / size.width / 2, halfY = bounds.height / size.height / 2
        middle.x = min(pointer.x + halfX * 0.8, max(pointer.x - halfX * 0.8, middle.x))
        middle.y = min(pointer.y + halfY * 0.8, max(pointer.y - halfY * 0.8, middle.y))
    }

    private func push(by delta: CGPoint) {
        // Slow is exact, fast gets far.
        let speed = 1 + min(2.5, hypot(delta.x, delta.y) / 12)
        let now = store.pointer ?? CGPoint(x: 0.5, y: 0.5)
        let size = board.bounds.size
        guard size.width > 0 else { return }
        let new = CGPoint(x: min(1, max(0, now.x + delta.x * speed / size.width)),
                          y: min(1, max(0, now.y + delta.y * speed / size.height)))
        store.send(.move(new))
        follow(new)
        place()
    }

    private func scroll(by delta: CGPoint) {
        // One notch of a wheel is 30 points of the finger.
        rest.x += delta.x / 30
        rest.y += delta.y / 30
        let step: (CGFloat) -> CGFloat = { ($0 * 4).rounded(.towardZero) / 4 }
        let now = CGPoint(x: step(rest.x), y: step(rest.y))
        guard now != .zero else { return }
        rest.x -= now.x
        rest.y -= now.y
        store.send(.scroll(-now.x, now.y))
    }

    // MARK: Touches

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        mouse = touch.type == .indirectPointer
        if gesture.numberOfTouches == 0 { onPad = !pad.isHidden && touch.location(in: self).y > board.frame.maxY }
        return true
    }

    func gestureRecognizer(_ one: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (one is UIPinchGestureRecognizer && other is UIPanGestureRecognizer)
            || (one is UIPanGestureRecognizer && other is UIPinchGestureRecognizer)
            || one is UIHoverGestureRecognizer || other is UIHoverGestureRecognizer
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        store.click(at: asTrackpad ? nil : point(gesture.location(in: self)))
    }

    @objc private func mouseRight(_ gesture: UITapGestureRecognizer) {
        store.click("right", at: point(gesture.location(in: self)))
    }

    @objc private func rightTapped(_ gesture: UITapGestureRecognizer) {
        store.click("right", at: asTrackpad ? nil : point(gesture.location(in: self)))
        Haptics.tap()
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        let place = gesture.location(in: self)
        switch gesture.state {
        case .began:
            last = place
            moved = false
            dragging = false
            if mouse {
                // A button that stays down is dragging from the first moment.
                store.send(.move(point(place)), .down("left"))
                dragging = true
                return
            }
            if !asTrackpad { store.send(.move(point(place))) }
            Haptics.tap()
        case .changed:
            let delta = CGPoint(x: place.x - last.x, y: place.y - last.y)
            if !moved, hypot(delta.x, delta.y) < 8 { return }
            moved = true
            if !dragging {
                dragging = true
                store.send(.down("left"))
            }
            if asTrackpad { push(by: delta) } else { store.send(.move(point(place))) }
            last = place
        case .ended:
            if dragging { store.send(.up("left")) } else { store.click("right") }
            dragging = false
        case .cancelled, .failed:
            if dragging { store.send(.up("left")) }
            dragging = false
        default: break
        }
    }

    @objc private func oneFinger(_ gesture: UIPanGestureRecognizer) {
        let place = gesture.location(in: self)
        // With a real mouse a pressed button means dragging.
        if mouse {
            switch gesture.state {
            case .began: store.send(.down("left"), .move(point(place)))
            case .changed: store.send(.move(point(place)))
            case .ended, .cancelled, .failed: store.send(.up("left"))
            default: break
            }
            return
        }
        if gesture.state == .began {
            last = place
            rest = .zero
            if !asTrackpad { store.send(.move(point(place))) }
            return
        }
        guard gesture.state == .changed else { return }
        let delta = CGPoint(x: place.x - last.x, y: place.y - last.y)
        last = place
        if asTrackpad { push(by: delta) } else { scroll(by: delta) }
    }

    @objc private func twoFingers(_ gesture: UIPanGestureRecognizer) {
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        if gesture.state == .began { rest = .zero }
        guard gesture.state == .changed else { return }
        // No touches: the wheel of a mouse or the iPad's trackpad.
        if gesture.numberOfTouches == 0 || asTrackpad {
            scroll(by: delta)
        } else if zoom > 1 {
            let size = board.bounds.size
            middle.x -= delta.x / size.width
            middle.y -= delta.y / size.height
            place()
        } else {
            scroll(by: delta)
        }
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began: startZoom = zoom
        case .changed:
            let fingers = gesture.location(in: self)
            let under = point(fingers)
            zoom = min(8, max(1, startZoom * gesture.scale))
            // What is between the fingers stays between them.
            let size = CGSize(width: fitted.width * zoom, height: fitted.height * zoom)
            guard size.width > 0 else { return }
            middle = CGPoint(x: under.x - (fingers.x - bounds.midX) / size.width, y: under.y - (fingers.y - bounds.midY) / size.height)
            place()
        default: break
        }
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        if gesture.state == .changed { store.send(.move(point(gesture.location(in: self)))) }
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    func insertText(_ text: String) { keys?.type(text, on: store) }
    func deleteBackward() { keys?.press("backspace", on: store) }

    override func becomeFirstResponder() -> Bool {
        let good = super.becomeFirstResponder()
        let keys = keys
        Task { @MainActor in keys?.open = good }
        return good
    }
    override func resignFirstResponder() -> Bool {
        let good = super.resignFirstResponder()
        let keys = keys
        if good { Task { @MainActor in keys?.open = false } }
        return good
    }

    /// Keys of a real keyboard that type nothing, and shortcuts.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var left = presses
        for press in presses {
            guard let key = press.key, let name = Self.name(of: key) else { continue }
            left.remove(press)
            let flags = key.modifierFlags
            var with: [String] = []
            // ⌘ does on the laptop what Ctrl does there.
            if flags.contains(.control) || flags.contains(.command) { with.append("ctrl") }
            if flags.contains(.alternate) { with.append("alt") }
            if flags.contains(.shift) { with.append("shift") }
            keys?.press(name, with: with, on: store)
        }
        if !left.isEmpty { super.pressesBegan(left, with: event) }
    }

    static func name(of key: UIKey) -> String? {
        switch key.keyCode {
        case .keyboardEscape: return "esc"
        case .keyboardUpArrow: return "up"
        case .keyboardDownArrow: return "down"
        case .keyboardLeftArrow: return "left"
        case .keyboardRightArrow: return "right"
        case .keyboardHome: return "home"
        case .keyboardEnd: return "end"
        case .keyboardPageUp: return "pageup"
        case .keyboardPageDown: return "pagedown"
        case .keyboardDeleteForward: return "delete"
        case .keyboardInsert: return "insert"
        case .keyboardTab: return "tab"
        default: break
        }
        let code = key.keyCode.rawValue
        let f1 = UIKeyboardHIDUsage.keyboardF1.rawValue
        if (f1..<(f1 + 12)).contains(code) { return "f\(code - f1 + 1)" }
        // Alt alone types letters like "@", so only Ctrl and ⌘ are shortcuts.
        let letter = key.charactersIgnoringModifiers.lowercased()
        guard !key.modifierFlags.isDisjoint(with: [.control, .command]), letter.count == 1,
              let c = letter.unicodeScalars.first, c.isASCII, CharacterSet.alphanumerics.contains(c) else { return nil }
        return letter
    }
}
