import CoreText
import SwiftUI
import UIKit

/// Draws a terminal and takes the keys. Everything is drawn by hand, cell by
/// cell: only then boxes, tables and full-screen programs line up.
final class TerminalCanvas: UIScrollView, UIKeyInput, UIScrollViewDelegate, UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate {
    private let surface = Surface()
    private var session: TerminalSession?
    private var prefs: TerminalPrefs?

    // What SwiftUI wants to know.
    var onFocus: ((Bool) -> Void)?
    var onAway: ((Bool) -> Void)?
    var onZoom: ((Double) -> Void)?
    var onLink: ((String) -> Void)?
    var onAsk: ((String) -> Void)?
    var onPaste: ((String) -> Void)?
    var onSwipe: ((Int) -> Void)?
    var onSize: ((Int, Int) -> Void)?
    /// Modifiers from the key bar for the next key; reading them uses them up.
    var takeModifiers: (() -> KeyModifiers)?

    private var theme = TerminalTheme.basalt
    private var look = ""
    private var size = 12.0
    private var cell = CGSize(width: 7, height: 15)
    private var ascent: CGFloat = 11
    private var fonts: [UIFont] = []
    private var following = true
    private var hasFocus = false
    private var cursorOn = true
    private var blinker: Timer?
    private var link: CADisplayLink?
    private var dirty = false
    private var lastDropped = 0
    private var flash: CGFloat = 0

    private(set) var selection: (TermPoint, TermPoint)?
    private var anchor: (TermPoint, TermPoint)?
    var marks: [(line: Int, from: Int, to: Int)] = [] { didSet { redraw() } }
    var mark = 0 { didSet { redraw() } }

    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private var wheel: CGFloat = 0
    private var zoomStart = 12.0
    private lazy var drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
    private var held: [UIKeyboardHIDUsage: Timer] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        alwaysBounceVertical = false
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        keyboardDismissMode = .none
        surface.isOpaque = true
        surface.isUserInteractionEnabled = false
        surface.contentMode = .redraw
        surface.canvas = self
        addSubview(surface)
        addInteraction(menu)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        double.numberOfTapsRequired = 2
        let triple = UITapGestureRecognizer(target: self, action: #selector(tripleTapped))
        triple.numberOfTapsRequired = 3
        double.require(toFail: triple)
        tap.require(toFail: double)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(pressed))
        hold.minimumPressDuration = 0.35
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        drag.delegate = self
        drag.allowedScrollTypesMask = .all
        [tap, double, triple, hold, pinch, drag].forEach(addGestureRecognizer)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped))
            swipe.numberOfTouchesRequired = 2
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }
        isAccessibilityElement = true
        accessibilityLabel = "Terminal"
        accessibilityTraits = [.allowsDirectInteraction]
    }
    required init?(coder: NSCoder) { nil }

    // MARK: - Setting up

    func show(_ session: TerminalSession, prefs: TerminalPrefs) {
        if self.session !== session {
            self.session?.onChange = nil
            self.session = session
            selection = nil
            marks = []
            following = true
            lastDropped = session.screen.dropped
            session.onChange = { [weak self] in self?.changed() }
            session.onBell = { [weak self] in self?.ring() }
        }
        self.prefs = prefs
        applyLook()
    }
    private func applyLook() {
        guard let prefs else { return }
        let look = "\(prefs.themeID) \(prefs.fontSize) \(prefs.face) \(prefs.spacing) \(prefs.columns) \(bounds.width) \(prefs.blink) \(prefs.cursor) \(hasFocus)"
        guard look != self.look else { return changed() }
        self.look = look
        theme = prefs.theme
        backgroundColor = UIColor(Color(hex: theme.background))
        indicatorStyle = theme.isLight ? .black : .white
        let new = prefs.size(for: bounds.width - 8)
        size = new
        fonts = [prefs.font(size: new), prefs.font(size: new, bold: true), prefs.font(size: new, italic: true), prefs.font(size: new, bold: true, italic: true)]
        cell = prefs.cell(size: new)
        let natural = fonts[0].ascender - fonts[0].descender
        ascent = ((cell.height - natural) / 2 + fonts[0].ascender).rounded()
        blink()
        fit()
        changed()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface.frame = bounds
    }
    override var frame: CGRect { didSet { if oldValue.size != frame.size { resized() } } }
    override var bounds: CGRect { didSet { if oldValue.size != bounds.size { resized() } } }
    private func resized() {
        if let prefs, prefs.columns > 0 { applyLook() } else { fit() }
        place()
        surface.setNeedsDisplay()
    }
    /// As many columns and rows as there is room for.
    private func fit() {
        guard bounds.width > 60, bounds.height > 40, !fonts.isEmpty else { return }
        let cols = max(10, Int((bounds.width - 8 + 0.01) / cell.width)), rows = max(3, Int(bounds.height / cell.height))
        onSize?(cols, rows)
        session?.resize(cols: cols, rows: rows)
    }

    // MARK: - Drawing

    private func changed() {
        dirty = true
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    /// However much arrives, it is drawn once per picture.
    @objc private func tick() {
        if dirty, session?.screen.synchronized != true {
            dirty = false
            place()
            surface.setNeedsDisplay()
        } else if !dirty {
            link?.invalidate()
            link = nil
        } else {
            // A program that never ends its update must not freeze the picture.
            patience += 1
            if patience < 12 { return }
        }
        patience = 0
    }
    private var patience = 0
    private func redraw() { surface.setNeedsDisplay() }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            link?.invalidate()
            link = nil
            blinker?.invalidate()
            blinker = nil
            held.values.forEach { $0.invalidate() }
            held = [:]
        } else {
            blink()
            changed()
        }
    }

    /// The first line that belongs to the page: full-screen programs have no
    /// history to scroll in.
    private var firstLine: Int { session.map { $0.screen.alternate ? $0.screen.history.count : 0 } ?? 0 }

    private func place() {
        guard let screen = session?.screen else { return }
        let height = CGFloat(screen.lineCount - firstLine) * cell.height
        if contentSize.height != height || contentSize.width != bounds.width { contentSize = CGSize(width: bounds.width, height: height) }
        // The rest that is no whole line stays below, not as half a line on top.
        let rest = max(0, bounds.height - CGFloat(screen.rows) * cell.height)
        let inset = rest < cell.height ? rest : 0
        if contentInset.bottom != inset { contentInset.bottom = inset }
        if screen.dropped > lastDropped {
            // Lines went away at the top: stay with the same text.
            let gone = screen.dropped - lastDropped
            if !following { contentOffset.y = max(0, contentOffset.y - CGFloat(gone) * cell.height) }
            selection = nil
        }
        lastDropped = screen.dropped
        isScrollEnabled = !screen.alternate && screen.mouse == .off
        if following { contentOffset.y = end }
    }
    /// Where the newest lines are in view; an empty rest below stays hidden
    /// before the cursor does.
    private var end: CGFloat {
        guard let screen = session?.screen else { return 0 }
        let last = max(0, contentSize.height + contentInset.bottom - bounds.height)
        return min(last, CGFloat(screen.cursorLine - firstLine) * cell.height)
    }
    func scrollToEnd() {
        following = true
        onAway?(false)
        setContentOffset(CGPoint(x: 0, y: end), animated: false)
        redraw()
    }
    func scroll(toLine line: Int) {
        following = false
        let y = CGFloat(line - firstLine) * cell.height - bounds.height / 3
        setContentOffset(CGPoint(x: 0, y: min(max(0, y), max(0, contentSize.height - bounds.height))), animated: false)
        onAway?(true)
        redraw()
    }
    /// To the prompt before or after the first visible line.
    func scrollToPrompt(_ step: Int) {
        guard let screen = session?.screen, !screen.alternate else { return }
        let here = Int((contentOffset.y + bounds.height / 3) / cell.height + 0.5)
        let prompts = screen.prompts
        if step < 0, let line = prompts.last(where: { $0 < here }) { scroll(toLine: line) }
        if step > 0 {
            if let line = prompts.first(where: { $0 > here }) { scroll(toLine: line) } else { scrollToEnd() }
        }
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if isDragging || isDecelerating {
            let near = contentOffset.y >= end - cell.height
            if following != near {
                following = near
                onAway?(!near)
            }
        }
        surface.frame = bounds
        redraw()
    }

    private func ring() {
        guard let bell = prefs?.bell else { return }
        if bell == .haptic || bell == .both { Haptics.tap() }
        if bell == .flash || bell == .both {
            flash = 0.25
            redraw()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.flash = 0
                self?.redraw()
            }
        }
    }
    private func blink() {
        blinker?.invalidate()
        blinker = nil
        cursorOn = true
        guard hasFocus, prefs?.blink == true, !UIAccessibility.isReduceMotionEnabled else { return }
        let timer = Timer(timeInterval: 0.55, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session?.screen.cursorBlinks != false else { return }
                self.cursorOn.toggle()
                self.redraw()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        blinker = timer
    }

    private final class Surface: UIView {
        weak var canvas: TerminalCanvas?
        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            canvas?.draw(in: context, size: bounds.size)
        }
    }

    private var colorCache: [UInt32: CGColor] = [:]
    private func color(_ hex: UInt32) -> CGColor {
        if let known = colorCache[hex] { return known }
        let new = CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        if colorCache.count > 4000 { colorCache = [:] }
        colorCache[hex] = new
        return new
    }
    private func hex(_ color: TermColor, _ otherwise: UInt32, bright: Bool = false) -> UInt32 {
        if let number = color.number { return theme.color(bright && number < 8 ? number + 8 : number) }
        return color.hex ?? otherwise
    }
    private func colors(_ style: TermStyle) -> (fg: UInt32, bg: UInt32) {
        var fg = hex(style.fg, theme.foreground, bright: style.flags.contains(.bold) && prefs?.boldIsBright == true)
        var bg = hex(style.bg, theme.background)
        if style.flags.contains(.inverse) { swap(&fg, &bg) }
        if style.flags.contains(.faint) { fg = Self.mix(fg, bg, 0.45) }
        if style.flags.contains(.hidden) { fg = bg }
        return (fg, bg)
    }
    private static func mix(_ a: UInt32, _ b: UInt32, _ share: Double) -> UInt32 {
        func part(_ shift: UInt32) -> UInt32 {
            UInt32(Double(a >> shift & 255) * (1 - share) + Double(b >> shift & 255) * share) << shift
        }
        return part(16) | part(8) | part(0)
    }

    private func draw(in context: CGContext, size canvas: CGSize) {
        context.setFillColor(color(theme.background))
        context.fill(CGRect(origin: .zero, size: canvas))
        guard let screen = session?.screen, !fonts.isEmpty else { return }
        let start = max(0, contentOffset.y)
        let first = Int(start / cell.height)
        let shift = CGFloat(first) * cell.height - contentOffset.y
        let count = Int(canvas.height / cell.height) + 2
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for offset in 0..<count {
            let number = firstLine + first + offset
            guard number < screen.lineCount else { break }
            draw(line: screen.line(number), number: number, y: shift + CGFloat(offset) * cell.height, screen: screen, in: context, width: canvas.width)
        }
        if flash > 0 {
            context.setFillColor(color(theme.foreground).copy(alpha: flash) ?? color(theme.foreground))
            context.fill(CGRect(origin: .zero, size: canvas))
        }
    }

    private func draw(line: TermLine, number: Int, y: CGFloat, screen: TerminalScreen, in context: CGContext, width: CGFloat) {
        let left: CGFloat = 4
        let cells = line.cells
        // The mark of a prompt: how its command ended.
        if line.prompt, prefs?.showResults == true, !screen.alternate {
            context.setFillColor(color(line.result.map { $0 == 0 ? theme.colors[2] : theme.colors[1] } ?? theme.colors[8]))
            context.fill(CGRect(x: 0, y: y + 2, width: 2, height: cell.height - 4))
        }
        let isCursorLine = number == screen.cursorLine && screen.cursorVisible
        var col = 0
        while col < cells.count {
            let look = cells[col].style
            var end = col + 1
            while end < cells.count, cells[end].style == look { end += 1 }
            let style = screen.styles[Int(look)]
            let (fg, bg) = colors(style)
            if bg != theme.background {
                context.setFillColor(color(bg))
                let x = (left + CGFloat(col) * cell.width).rounded(), to = (left + CGFloat(end) * cell.width).rounded()
                context.fill(CGRect(x: x, y: y, width: to - x, height: cell.height))
            }
            drawMarks(number: number, from: col, to: end, y: y, in: context)
            drawText(cells, col, end, style: style, color: fg, y: y, screen: screen, in: context)
            col = end
        }
        if isCursorLine { drawCursor(line, y: y, screen: screen, in: context) }
    }
    /// Selection and search results, between background and text.
    private func drawMarks(number: Int, from: Int, to: Int, y: CGFloat, in context: CGContext) {
        func fill(_ a: Int, _ b: Int, _ hex: UInt32, _ alpha: CGFloat) {
            let (a, b) = (max(a, from), min(b, to))
            guard a < b else { return }
            context.setFillColor(color(hex).copy(alpha: alpha) ?? color(hex))
            context.fill(CGRect(x: 4 + CGFloat(a) * cell.width, y: y, width: CGFloat(b - a) * cell.width, height: cell.height))
        }
        if let (a, b) = selection, number >= a.line, number <= b.line {
            fill(number == a.line ? a.col : 0, number == b.line ? b.col + 1 : Int.max, theme.selection, 1)
        }
        guard !marks.isEmpty else { return }
        // Sorted by line: a page of a long log looks at a few only.
        var low = 0, high = marks.count
        while low < high {
            let middle = (low + high) / 2
            if marks[middle].line < number { low = middle + 1 } else { high = middle }
        }
        while low < marks.count, marks[low].line == number {
            fill(marks[low].from, marks[low].to + 1, theme.colors[3], low == mark ? 0.85 : 0.35)
            low += 1
        }
    }

    private func drawText(_ cells: [TermCell], _ from: Int, _ to: Int, style: TermStyle, color fg: UInt32, y: CGFloat, screen: TerminalScreen, in context: CGContext) {
        let font = fonts[(style.flags.contains(.bold) ? 1 : 0) + (style.flags.contains(.italic) ? 2 : 0)]
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(cgColor: color(fg)), .ligature: 0]
        var col = from
        while col < to {
            let cell = cells[col]
            if cell.code == 0 || cell.code == 32 {
                col += 1
                continue
            }
            if cell.code >= 0x2500, cell.code <= 0x259F, BoxDrawing.draw(cell.code, in: box(col, y), color: color(fg), context: context) {
                col += 1
                continue
            }
            // Letters of the font itself keep the raster; everything else
            // (emoji, Chinese) is put into its own place.
            var text = "", end = col
            while end < to, cells[end].code >= 32, cells[end].code < 0x250 {
                text.unicodeScalars.append(Unicode.Scalar(cells[end].code) ?? " ")
                end += 1
            }
            if end == col {
                text = screen.text(of: cell)
                end = col + max(1, Int(cell.width))
            }
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            var x = 4 + CGFloat(col) * self.cell.width
            if cell.code >= 0x250 {
                let room = CGFloat(max(1, Int(cell.width))) * self.cell.width
                let width = CTLineGetTypographicBounds(line, nil, nil, nil)
                if width > Double(room) + 1 {
                    // A sign wider than its place is made to fit.
                    context.saveGState()
                    context.translateBy(x: x, y: y + ascent)
                    context.scaleBy(x: room / width, y: room / width)
                    context.textPosition = .zero
                    CTLineDraw(line, context)
                    context.restoreGState()
                    col = end
                    continue
                }
                x += (room - width) / 2
            }
            context.textPosition = CGPoint(x: x, y: y + ascent)
            CTLineDraw(line, context)
            col = end
        }
        let link = style.link > 0
        if style.flags.isDisjoint(with: [.underline, .doubleUnderline, .curlyUnderline, .strike, .overline]) && !link { return }
        context.setStrokeColor(color(hex(style.line, fg)))
        context.setLineWidth(1)
        let (a, b) = (4 + CGFloat(from) * cell.width, 4 + CGFloat(to) * cell.width)
        func stroke(_ height: CGFloat, dashed: Bool = false) {
            context.setLineDash(phase: 0, lengths: dashed ? [2, 2] : [])
            context.move(to: CGPoint(x: a, y: height))
            context.addLine(to: CGPoint(x: b, y: height))
            context.strokePath()
        }
        let base = min(y + ascent + 2, y + cell.height - 1)
        if style.flags.contains(.curlyUnderline) {
            context.setLineDash(phase: 0, lengths: [])
            context.move(to: CGPoint(x: a, y: base))
            var x = a, up = true
            while x < b {
                x += 2
                context.addLine(to: CGPoint(x: min(x, b), y: base + (up ? -1 : 1)))
                up.toggle()
            }
            context.strokePath()
        } else if style.flags.contains(.doubleUnderline) {
            stroke(base - 1)
            stroke(base + 1)
        } else if style.flags.contains(.underline) {
            stroke(base)
        } else if link {
            stroke(base, dashed: true)
        }
        if style.flags.contains(.strike) { stroke(y + ascent - fonts[0].xHeight / 2) }
        if style.flags.contains(.overline) { stroke(y + 1) }
        context.setLineDash(phase: 0, lengths: [])
    }
    private func box(_ col: Int, _ y: CGFloat) -> CGRect {
        CGRect(x: 4 + CGFloat(col) * cell.width, y: y, width: cell.width, height: cell.height)
    }

    private func drawCursor(_ line: TermLine, y: CGFloat, screen: TerminalScreen, in context: CGContext) {
        guard session?.info.running == true, screen.col < line.cells.count else { return }
        let under = line.cells[screen.col]
        var place = box(screen.col, y)
        if under.width == 2 { place.size.width *= 2 }
        context.setFillColor(color(theme.cursor))
        guard hasFocus else {
            context.setStrokeColor(color(theme.cursor))
            context.setLineWidth(1)
            context.stroke(place.insetBy(dx: 0.5, dy: 0.5))
            return
        }
        guard cursorOn else { return }
        let shape: TerminalScreen.CursorShape = switch prefs?.cursor ?? .program {
        case .program: screen.cursorShape
        case .block: .block
        case .bar: .bar
        case .underline: .underline
        }
        switch shape {
        case .bar: context.fill(CGRect(x: place.minX, y: place.minY, width: 2, height: place.height))
        case .underline: context.fill(CGRect(x: place.minX, y: place.maxY - 2, width: place.width, height: 2))
        case .block:
            context.fill(place)
            let style = screen.styles[Int(under.style)]
            drawText(line.cells, screen.col, min(screen.col + max(1, Int(under.width)), line.cells.count), style: style, color: theme.background, y: y, screen: screen, in: context)
        }
    }

    // MARK: - Fingers

    private func point(_ place: CGPoint) -> TermPoint {
        let screen = session?.screen
        let line = firstLine + Int(max(0, place.y) / cell.height)
        return TermPoint(line: min(line, (screen?.lineCount ?? 1) - 1), col: min(max(0, Int((place.x - 4) / cell.width)), (screen?.cols ?? 1) - 1))
    }
    /// In rows of the window, for programs that use the mouse.
    private func spot(_ place: CGPoint) -> (col: Int, row: Int) {
        let point = point(place)
        return (point.col, max(0, point.line - (session?.screen.history.count ?? 0)))
    }
    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let place = tap.location(in: self)
        if selection != nil {
            select(nil)
            return
        }
        guard let session else { return }
        if let link = session.screen.link(at: point(place)) {
            onLink?(link)
            return
        }
        if hasFocus, session.screen.mouse != .off {
            let (col, row) = spot(place)
            session.type(TerminalKeys.mouse(button: 0, col: col, row: row, down: true, sgr: session.screen.mouseSGR)
                         + TerminalKeys.mouse(button: 0, col: col, row: row, down: false, sgr: session.screen.mouseSGR))
            return
        }
        if hasFocus {
            moveCursor(to: point(place))
        } else {
            _ = becomeFirstResponder()
        }
    }
    /// A tap on the line one is typing puts the cursor there, by arrow keys.
    private func moveCursor(to point: TermPoint) {
        guard let session, !session.info.busy, !session.screen.alternate, session.info.marks else { return }
        let screen = session.screen
        guard screen.wholeLine(screen.cursorLine).contains(point.line) else { return }
        let steps = (point.line - screen.cursorLine) * screen.cols + min(point.col, max(screen.line(point.line).used, screen.col)) - screen.col
        guard steps != 0, abs(steps) < 500 else { return }
        session.type(String(repeating: TerminalKeys.encode(steps > 0 ? .right : .left, application: screen.applicationCursor), count: abs(steps)))
    }
    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        guard let screen = session?.screen else { return }
        select(screen.word(at: point(tap.location(in: self))))
        showMenu(at: tap.location(in: self))
    }
    @objc private func tripleTapped(_ tap: UITapGestureRecognizer) {
        guard let screen = session?.screen else { return }
        let lines = screen.wholeLine(point(tap.location(in: self)).line)
        select((TermPoint(line: lines.lowerBound, col: 0), TermPoint(line: lines.upperBound, col: max(0, screen.line(lines.upperBound).used - 1))))
        showMenu(at: tap.location(in: self))
    }
    /// Hold and drag to select, first by word.
    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard let screen = session?.screen else { return }
        let place = press.location(in: self)
        switch press.state {
        case .began:
            Haptics.tap()
            anchor = screen.word(at: point(place))
            select(anchor)
        case .changed:
            guard let anchor else { return }
            let here = point(place)
            select(here < anchor.0 ? (here, anchor.1) : (anchor.0, max(here, anchor.1)))
            // At the edge the page moves along.
            let y = place.y - contentOffset.y
            if isScrollEnabled, y < 30 || y > bounds.height - 30 {
                following = false
                contentOffset.y = min(max(0, contentOffset.y + (y < 30 ? -cell.height : cell.height)), max(0, contentSize.height - bounds.height))
            }
        case .ended:
            showMenu(at: place)
            if prefs?.copyOnSelect == true { copy(nil) }
        default: break
        }
    }
    private func select(_ new: (TermPoint, TermPoint)?) {
        selection = new
        redraw()
    }
    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        if pinch.state == .began { zoomStart = size }
        let new = (zoomStart * pinch.scale * 2).rounded() / 2
        if pinch.state == .changed || pinch.state == .ended, new != size { onZoom?(new) }
    }
    @objc private func swiped(_ swipe: UISwipeGestureRecognizer) { onSwipe?(swipe.direction == .left ? 1 : -1) }

    /// In full-screen programs a drag is the mouse wheel, or the arrow keys
    /// when the program does not know a mouse.
    @objc private func dragged(_ drag: UIPanGestureRecognizer) {
        guard let session, !isScrollEnabled else { return }
        if drag.state == .began { wheel = 0 }
        wheel += drag.translation(in: self).y
        drag.setTranslation(.zero, in: self)
        let step = cell.height * 1.5
        while abs(wheel) >= step {
            let up = wheel > 0
            wheel -= up ? step : -step
            if session.screen.mouse != .off {
                let (col, row) = spot(drag.location(in: self))
                session.type(TerminalKeys.mouse(button: up ? 64 : 65, col: col, row: row, down: true, sgr: session.screen.mouseSGR))
            } else {
                session.press(up ? .up : .down)
            }
        }
    }
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        gesture === drag ? !isScrollEnabled : super.gestureRecognizerShouldBegin(gesture)
    }

    // MARK: - Menu

    private func showMenu(at place: CGPoint) {
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: place))
    }
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        var all: [UIMenuElement] = []
        if let text = selectedText, !text.isEmpty {
            all.append(UIAction(title: "Copy") { [weak self] _ in self?.copy(nil) })
            if !text.contains("\n") {
                all.append(UIAction(title: "Type it") { [weak self] _ in
                    self?.session?.type(text)
                    self?.select(nil)
                })
            }
            all.append(UIAction(title: "Ask the model") { [weak self] _ in
                self?.select(nil)
                self?.onAsk?(text)
            })
        }
        all.append(UIAction(title: "Paste") { [weak self] _ in self?.paste(nil) })
        all.append(UIAction(title: "Select all") { [weak self] _ in self?.selectAll(nil) })
        return UIMenu(children: all)
    }
    var selectedText: String? {
        guard let selection, let screen = session?.screen else { return nil }
        return screen.text(from: selection.0, to: selection.1)
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): selection != nil
        case #selector(paste(_:)): UIPasteboard.general.hasStrings
        case #selector(selectAll(_:)): true
        default: false
        }
    }
    override func copy(_ sender: Any?) {
        guard let text = selectedText, !text.isEmpty else { return }
        UIPasteboard.general.string = text
        Haptics.success()
        if prefs?.copyOnSelect != true || sender != nil { select(nil) }
    }
    override func paste(_ sender: Any?) {
        if let text = UIPasteboard.general.string, !text.isEmpty { onPaste?(text) }
    }
    override func selectAll(_ sender: Any?) {
        guard let screen = session?.screen else { return }
        select((TermPoint(line: firstLine, col: 0), TermPoint(line: screen.lineCount - 1, col: screen.cols - 1)))
        showMenu(at: CGPoint(x: bounds.midX, y: contentOffset.y + bounds.height / 3))
    }

    // MARK: - Keys

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    // Typing code, not prose.
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var smartInsertDeleteType: UITextSmartInsertDeleteType { get { .no } set {} }
    var keyboardAppearance: UIKeyboardAppearance { get { theme.isLight ? .light : .dark } set {} }

    override func becomeFirstResponder() -> Bool {
        let good = super.becomeFirstResponder()
        if good { focus(true) }
        return good
    }
    override func resignFirstResponder() -> Bool {
        let good = super.resignFirstResponder()
        if good { focus(false) }
        return good
    }
    private func focus(_ on: Bool) {
        hasFocus = on
        onFocus?(on)
        if session?.screen.focusEvents == true { session?.type(on ? "\u{1B}[I" : "\u{1B}[O") }
        blink()
        redraw()
    }
    private func typed() {
        cursorOn = true
        if selection != nil { select(nil) }
        if !following { scrollToEnd() }
    }
    func insertText(_ text: String) {
        typed()
        let mods = takeModifiers?() ?? []
        if text == "\n" {
            session?.press(.enter, mods)
        } else if text == "\t" {
            session?.press(.tab, mods)
        } else {
            session?.press(.text(text), mods)
        }
    }
    func deleteBackward() {
        typed()
        session?.press(.backspace, takeModifiers?() ?? [])
    }

    private static let special: [UIKeyboardHIDUsage: TerminalKey] = {
        var all: [UIKeyboardHIDUsage: TerminalKey] = [
            .keyboardUpArrow: .up, .keyboardDownArrow: .down, .keyboardLeftArrow: .left, .keyboardRightArrow: .right,
            .keyboardHome: .home, .keyboardEnd: .end, .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown,
            .keyboardInsert: .insert, .keyboardDeleteForward: .delete, .keyboardEscape: .escape, .keyboardTab: .tab,
            .keyboardReturnOrEnter: .enter, .keypadEnter: .enter, .keyboardDeleteOrBackspace: .backspace]
        let functions: [UIKeyboardHIDUsage] = [.keyboardF1, .keyboardF2, .keyboardF3, .keyboardF4, .keyboardF5, .keyboardF6,
                                               .keyboardF7, .keyboardF8, .keyboardF9, .keyboardF10, .keyboardF11, .keyboardF12]
        for (index, key) in functions.enumerated() { all[key] = .function(index + 1) }
        return all
    }()
    /// What a key of a real keyboard means here; nil = ordinary text.
    private func meaning(_ key: UIKey) -> (TerminalKey, KeyModifiers)? {
        let flags = key.modifierFlags
        if flags.contains(.command) { return nil }
        var mods: KeyModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.alternate) { mods.insert(.alt) }
        if flags.contains(.control) { mods.insert(.control) }
        if let special = Self.special[key.keyCode] { return (special, mods) }
        // Without the setting, Option types signs like | and @.
        let alt = mods.contains(.alt) && prefs?.optionIsAlt == true
        guard mods.contains(.control) || alt, !key.charactersIgnoringModifiers.isEmpty else { return nil }
        return (.text(key.charactersIgnoringModifiers), mods.subtracting(.shift).subtracting(alt ? [] : .alt))
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = presses
        for press in presses {
            guard let key = press.key, let (special, mods) = meaning(key) else { continue }
            rest.remove(press)
            typed()
            // Shift and Page keys scroll here, as at the laptop.
            if mods == .shift, special == .pageUp || special == .pageDown, isScrollEnabled {
                following = false
                let y = contentOffset.y + (special == .pageUp ? -1 : 1) * bounds.height * 0.9
                contentOffset.y = min(max(0, y), end)
                if contentOffset.y >= end { following = true }
                onAway?(!following)
                continue
            }
            session?.press(special, mods)
            held[key.keyCode]?.invalidate()
            let first = Timer(timeInterval: 0.4, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.repeatKey(key.keyCode, special, mods) }
            }
            RunLoop.main.add(first, forMode: .common)
            held[key.keyCode] = first
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
    private func repeatKey(_ code: UIKeyboardHIDUsage, _ key: TerminalKey, _ mods: KeyModifiers) {
        guard held[code] != nil else { return }
        let timer = Timer(timeInterval: 0.045, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.session?.press(key, mods) }
        }
        RunLoop.main.add(timer, forMode: .common)
        held[code] = timer
    }
    private func release(_ presses: Set<UIPress>) {
        for press in presses {
            guard let code = press.key?.keyCode else { continue }
            held[code]?.invalidate()
            held[code] = nil
        }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses)
        super.pressesEnded(presses, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses)
        super.pressesCancelled(presses, with: event)
    }

    // VoiceOver reads what is on the screen now.
    override var accessibilityValue: String? {
        get {
            guard let screen = session?.screen else { return nil }
            let last = screen.lineCount - 1
            return screen.text(from: TermPoint(line: max(0, last - screen.rows + 1), col: 0), to: TermPoint(line: last, col: screen.cols - 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {}
    }
}

/// Lines and blocks (U+2500 to U+259F) drawn as shapes: the ones of a font
/// leave gaps between two rows.
enum BoxDrawing {
    /// Up, right, down, left: 0 nothing, 1 thin, 2 thick, 3 double.
    private static let arms: [UInt32: [Int]] = {
        var all: [UInt32: [Int]] = [
            0x2500: [0, 1, 0, 1], 0x2501: [0, 2, 0, 2], 0x2502: [1, 0, 1, 0], 0x2503: [2, 0, 2, 0],
            0x250C: [0, 1, 1, 0], 0x250F: [0, 2, 2, 0], 0x2510: [0, 0, 1, 1], 0x2513: [0, 0, 2, 2],
            0x2514: [1, 1, 0, 0], 0x2517: [2, 2, 0, 0], 0x2518: [1, 0, 0, 1], 0x251B: [2, 0, 0, 2],
            0x251C: [1, 1, 1, 0], 0x2523: [2, 2, 2, 0], 0x2524: [1, 0, 1, 1], 0x252B: [2, 0, 2, 2],
            0x252C: [0, 1, 1, 1], 0x2533: [0, 2, 2, 2], 0x2534: [1, 1, 0, 1], 0x253B: [2, 2, 0, 2],
            0x253C: [1, 1, 1, 1], 0x254B: [2, 2, 2, 2], 0x2550: [0, 3, 0, 3], 0x2551: [3, 0, 3, 0],
            0x2554: [0, 3, 3, 0], 0x2557: [0, 0, 3, 3], 0x255A: [3, 3, 0, 0], 0x255D: [3, 0, 0, 3],
            0x2560: [3, 3, 3, 0], 0x2563: [3, 0, 3, 3], 0x2566: [0, 3, 3, 3], 0x2569: [3, 3, 0, 3], 0x256C: [3, 3, 3, 3],
            0x251D: [1, 2, 1, 0], 0x2525: [1, 0, 1, 2], 0x2520: [2, 1, 2, 0], 0x2528: [2, 0, 2, 1],
            0x252F: [0, 2, 1, 2], 0x2537: [1, 2, 0, 2], 0x2530: [0, 1, 2, 1], 0x2538: [2, 1, 0, 1], 0x253F: [1, 2, 1, 2], 0x2542: [2, 1, 2, 1],
        ]
        for (index, arms) in [[0, 0, 0, 1], [1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [0, 0, 0, 2], [2, 0, 0, 0], [0, 2, 0, 0], [0, 0, 2, 0]].enumerated() {
            all[0x2574 + UInt32(index)] = arms
        }
        return all
    }()

    /// False when the font has to draw it.
    static func draw(_ code: UInt32, in box: CGRect, color: CGColor, context: CGContext) -> Bool {
        context.setFillColor(color)
        if code >= 0x2580 { return block(code, box, color, context) }
        let thin = max(1, (box.width / 8).rounded())
        let middle = CGPoint(x: box.midX.rounded(), y: box.midY.rounded())
        if code >= 0x256D && code <= 0x2570 {
            // Round corners.
            let radius = min(box.width, box.height) / 2
            let right = code == 0x256D || code == 0x2570, down = code == 0x256D || code == 0x256E
            context.setStrokeColor(color)
            context.setLineWidth(thin)
            let centre = CGPoint(x: middle.x + thin / 2, y: middle.y + thin / 2)
            context.move(to: CGPoint(x: centre.x, y: down ? box.maxY : box.minY))
            context.addLine(to: CGPoint(x: centre.x, y: centre.y + (down ? radius : -radius)))
            context.addQuadCurve(to: CGPoint(x: centre.x + (right ? radius : -radius), y: centre.y), control: centre)
            context.addLine(to: CGPoint(x: right ? box.maxX : box.minX, y: centre.y))
            context.strokePath()
            return true
        }
        guard let arms = arms[code] else { return false }
        func arm(_ kind: Int, vertical: Bool, from: CGFloat, to: CGFloat) {
            guard kind > 0 else { return }
            let width = kind == 2 ? thin * 2 : thin
            for shift in kind == 3 ? [-thin, thin] : [0] {
                if vertical {
                    context.fill(CGRect(x: middle.x + shift - (kind == 2 ? thin / 2 : 0), y: from, width: width, height: to - from))
                } else {
                    context.fill(CGRect(x: from, y: middle.y + shift - (kind == 2 ? thin / 2 : 0), width: to - from, height: width))
                }
            }
        }
        // A double line reaches to the outer line of the one it meets.
        let reach = arms.contains(3) ? thin * 2 : thin
        let back = arms.contains(3) ? thin : 0
        arm(arms[0], vertical: true, from: box.minY, to: middle.y + reach)
        arm(arms[2], vertical: true, from: middle.y - back, to: box.maxY)
        arm(arms[1], vertical: false, from: middle.x - back, to: box.maxX)
        arm(arms[3], vertical: false, from: box.minX, to: middle.x + reach)
        return true
    }

    private static func block(_ code: UInt32, _ box: CGRect, _ color: CGColor, _ context: CGContext) -> Bool {
        func part(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            context.fill(CGRect(x: box.minX + box.width * x, y: box.minY + box.height * y, width: box.width * width, height: box.height * height))
        }
        switch code {
        case 0x2580: part(0, 0, 1, 0.5)
        case 0x2581...0x2588:
            let share = CGFloat(code - 0x2580) / 8
            part(0, 1 - share, 1, share)
        case 0x2589...0x258F: part(0, 0, CGFloat(0x2590 - code) / 8, 1)
        case 0x2590: part(0.5, 0, 0.5, 1)
        case 0x2591...0x2593:
            context.setFillColor(color.copy(alpha: CGFloat(code - 0x2590) * 0.25) ?? color)
            context.fill(box)
        case 0x2594: part(0, 0, 1, 0.125)
        case 0x2595: part(0.875, 0, 0.125, 1)
        default:
            // Quarters: upper left 1, upper right 2, lower left 4, lower right 8.
            let quarters: [Int] = [4, 8, 1, 13, 9, 7, 11, 2, 6, 14]
            let set = quarters[Int(code - 0x2596)]
            for (index, place) in [(0.0, 0.0), (0.5, 0.0), (0.0, 0.5), (0.5, 0.5)].enumerated() where set & (1 << index) != 0 {
                part(place.0, place.1, 0.5, 0.5)
            }
        }
        return true
    }
}

/// The canvas in SwiftUI.
struct TerminalSurface: UIViewRepresentable {
    @ObservedObject var session: TerminalSession
    @ObservedObject var prefs: TerminalPrefs
    let control: TerminalControl

    func makeUIView(context: Context) -> TerminalCanvas {
        let view = TerminalCanvas()
        control.attach(view)
        return view
    }
    func updateUIView(_ view: TerminalCanvas, context: Context) {
        control.attach(view)
        view.show(session, prefs: prefs)
    }
}

/// What the buttons around a terminal do with it.
@MainActor
final class TerminalControl: ObservableObject {
    @Published var focused = false
    /// Scrolled up, away from the newest lines.
    @Published var away = false
    @Published var control = false
    @Published var alt = false
    @Published private(set) var found = 0
    @Published private(set) var current = 0

    weak var view: TerminalCanvas?
    var onLink: ((String) -> Void)?
    var onAsk: ((String) -> Void)?
    var onPaste: ((String) -> Void)?
    var onSwipe: ((Int) -> Void)?
    var onZoom: ((Double) -> Void)?
    var onSize: ((Int, Int) -> Void)?

    func attach(_ view: TerminalCanvas) {
        guard self.view !== view else { return }
        self.view = view
        // Not while SwiftUI is drawing.
        view.onFocus = { [weak self] on in DispatchQueue.main.async { self?.focused = on } }
        view.onAway = { [weak self] on in DispatchQueue.main.async { if self?.away != on { self?.away = on } } }
        view.onLink = { [weak self] in self?.onLink?($0) }
        view.onAsk = { [weak self] in self?.onAsk?($0) }
        view.onPaste = { [weak self] in self?.onPaste?($0) }
        view.onSwipe = { [weak self] in self?.onSwipe?($0) }
        view.onZoom = { [weak self] size in DispatchQueue.main.async { self?.onZoom?(size) } }
        view.onSize = { [weak self] cols, rows in self?.onSize?(cols, rows) }
        view.takeModifiers = { [weak self] in self?.takeModifiers() ?? [] }
    }
    func takeModifiers() -> KeyModifiers {
        var mods: KeyModifiers = []
        if control { mods.insert(.control) }
        if alt { mods.insert(.alt) }
        if !mods.isEmpty { DispatchQueue.main.async { (self.control, self.alt) = (false, false) } }
        return mods
    }
    func toggleKeyboard() {
        guard let view else { return }
        if view.isFirstResponder { _ = view.resignFirstResponder() } else { _ = view.becomeFirstResponder() }
    }

    func find(_ text: String, in screen: TerminalScreen) {
        let marks = screen.find(text)
        view?.marks = marks
        found = marks.count
        current = max(0, marks.count - 1)
        view?.mark = current
        if let last = marks.last { view?.scroll(toLine: last.line) }
    }
    func step(_ by: Int) {
        guard let view, !view.marks.isEmpty else { return }
        current = (current + by + view.marks.count) % view.marks.count
        view.mark = current
        view.scroll(toLine: view.marks[current].line)
    }
    func endSearch() {
        view?.marks = []
        (found, current) = (0, 0)
    }
}
