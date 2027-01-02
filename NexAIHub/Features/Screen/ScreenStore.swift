import SwiftUI
import UIKit

struct ScreenInfo: Codable {
    struct Monitor: Codable, Hashable, Identifiable {
        var id: Int
        var width: Int
        var height: Int
        var main: Bool
    }

    var state: String
    var message: String
    var screens: [Monitor]
}

/// What comes with each picture, in the header X-Frame.
struct ScreenFrameInfo: Codable {
    var n: String
    var state: String
    var message: String?
    var width: Int?
    var height: Int?
    var pointer: [Double]?
    var part: [Double]?
}

/// One thing the mouse or keyboard does. Places go from 0 to 1.
struct ScreenEvent: Encodable, Equatable {
    var `do`: String
    var x: Double?
    var y: Double?
    var dx: Double?
    var dy: Double?
    var button: String?
    var text: String?
    var key: String?
    var with: [String]?

    static func move(_ point: CGPoint) -> ScreenEvent { .init(do: "move", x: point.x, y: point.y) }
    static func down(_ button: String) -> ScreenEvent { .init(do: "down", button: button) }
    static func up(_ button: String) -> ScreenEvent { .init(do: "up", button: button) }
    static func scroll(_ dx: Double, _ dy: Double) -> ScreenEvent { .init(do: "scroll", dx: dx, dy: dy) }
    static func type(_ text: String) -> ScreenEvent { .init(do: "text", text: text) }
    static func press(_ key: String, _ with: [String] = []) -> ScreenEvent {
        .init(do: "key", key: key, with: with.isEmpty ? nil : with)
    }
}

struct ScreenInput: Encodable {
    var screen: Int
    var events: [ScreenEvent]
}

extension BridgeClient {
    func screen() async throws -> ScreenInfo {
        try await send(ScreenInfo.self, method: "GET", path: "/v1/screen")
    }

    /// The next picture that differs from `seen`. Without data nothing changed.
    func screenFrame(screen: Int, width: Int, quality: Int, part: CGRect, seen: String,
                     who: String) async throws -> (ScreenFrameInfo, Data) {
        let cut = [part.minX, part.minY, part.width, part.height].map { String(format: "%.4f", $0) }.joined(separator: ",")
        guard let request = makeRequest(method: "GET",
                                        path: "/v1/screen/frame?screen=\(screen)&width=\(width)&quality=\(quality)&part=\(cut)&seen=\(Self.escape(seen))&who=\(who)",
                                        timeoutOverride: 25) else { throw BridgeError.offline }
        do {
            let (data, response) = try await session.data(for: request)
            try Self.check(response, data)
            guard let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Frame") else { throw BridgeError.offline }
            return (try BridgeJSON.decoder.decode(ScreenFrameInfo.self, from: Data(header.utf8)), data)
        } catch {
            throw mapError(error)
        }
    }

    /// Turns the laptop's screen on and waits for it.
    func wakeScreen() async throws {
        _ = try await send(ScreenInfo.self, method: "POST", path: "/v1/screen/wake")
    }

    func screenInput(_ input: ScreenInput) async throws {
        guard let request = makeRequest(method: "POST", path: "/v1/screen/input", body: try body(input)) else { throw BridgeError.offline }
        do {
            let (data, response) = try await session.data(for: request)
            try Self.check(response, data)
        } catch {
            throw mapError(error)
        }
    }
}

/// The live picture of the laptop's screen and the way back.
@MainActor
final class ScreenStore: ObservableObject {
    enum Quality: String, CaseIterable, Identifiable {
        case auto, sharp, fast
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: "By the connection"
            case .sharp: "Sharp"
            case .fast: "Fast"
            }
        }
    }

    struct Picture {
        var image: UIImage
        /// Where on the screen it belongs, from 0 to 1.
        var part: CGRect
    }

    @Published private(set) var info: ScreenInfo?
    /// The whole screen, and a sharper part of it while zoomed in.
    @Published private(set) var whole: Picture?
    @Published private(set) var detail: Picture?
    @Published private(set) var pointer: CGPoint?
    @Published private(set) var size = CGSize(width: 16, height: 10)
    /// Why nothing can be seen: locked, no desktop.
    @Published private(set) var blocked: String?
    @Published private(set) var problem: String?
    /// Waking the screen may help.
    @Published private(set) var sleeping = false
    @Published private(set) var waking = false
    @Published private(set) var rate = ""
    @Published var screen = 0 { didSet { if screen != oldValue { again() } } }
    @Published var quality: Quality {
        didSet {
            UserDefaults.standard.set(quality.rawValue, forKey: "screen.quality")
            again()
        }
    }

    var onProblem: ((String) -> Void)?
    private weak var connection: ConnectionManager?
    private let who = UUID().uuidString
    private var loop: Task<Void, Never>?
    private var request: Task<(ScreenFrameInfo, Data), Error>?
    private var part = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var points: CGFloat = 1200
    private var seen = ""
    /// 0 is the best, 3 the most frugal.
    private var thrift = 1
    private var counted: [(time: Date, bytes: Int)] = []
    private var settle: Task<Void, Never>?
    private var waiting: [ScreenEvent] = []
    private var sending = false

    init() {
        quality = UserDefaults.standard.string(forKey: "screen.quality").flatMap(Quality.init) ?? .auto
    }

    // MARK: Pictures

    func start(_ connection: ConnectionManager) {
        self.connection = connection
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.next()
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        request?.cancel()
        settle?.cancel()
    }

    /// The part that can be seen, and how many points wide it is drawn.
    func show(_ new: CGRect, points: CGFloat) {
        let new = new.width > 0.97 ? CGRect(x: 0, y: 0, width: 1, height: 1) : new
        guard abs(new.minX - part.minX) + abs(new.minY - part.minY) + abs(new.width - part.width) > 0.002
            || abs(points - self.points) > 40 else { return }
        part = new
        self.points = points
        settle?.cancel()
        settle = Task { [weak self] in
            // While two fingers still move, no picture would fit.
            try? await Task.sleep(nanoseconds: 120_000_000)
            if !Task.isCancelled { self?.again() }
        }
    }

    private func again() {
        seen = ""
        request?.cancel()
    }

    private var wish: (width: Int, quality: Int) {
        let full = Int(points * UIScreen.main.scale)
        switch quality {
        case .sharp: return (min(full, 2880), 80)
        case .fast: return (min(full, 960), 35)
        case .auto:
            let steps: [(Int, Int)] = [(2560, 75), (1920, 62), (1280, 50), (900, 35)]
            return (min(full, steps[thrift].0), steps[thrift].1)
        }
    }

    private func next() async {
        guard let connection else {
            // Never without a pause: this runs in a circle on the main thread.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            return
        }
        let wish = wish, asked = part, screen = screen, seen = seen, who = who
        let task = Task { @MainActor in
            try await connection.call {
                try await $0.screenFrame(screen: screen, width: wish.width, quality: wish.quality, part: asked, seen: seen, who: who)
            }
        }
        request = task
        let began = Date()
        do {
            let (frame, data) = try await task.value
            problem = nil
            blocked = frame.state == "ok" ? nil : frame.message
            sleeping = ["dark", "saver", "locked"].contains(frame.state)
            // Something else is wanted meanwhile: this one is old.
            guard screen == self.screen, !task.isCancelled else { return }
            self.seen = frame.n
            if let p = frame.pointer, p.count == 2 { pointer = CGPoint(x: p[0], y: p[1]) } else { pointer = nil }
            if let w = frame.width, let h = frame.height, w > 0, h > 0, size != CGSize(width: w, height: h) {
                size = CGSize(width: w, height: h)
            }
            guard !data.isEmpty else { return }
            let image = await Task.detached(priority: .userInitiated) { UIImage(data: data)?.preparingForDisplay() }.value
            guard let image else { return }
            let p = frame.part ?? [0, 0, 1, 1]
            let place = p.count == 4 ? CGRect(x: p[0], y: p[1], width: p[2], height: p[3]) : CGRect(x: 0, y: 0, width: 1, height: 1)
            if place.width > 0.99 {
                whole = Picture(image: image, part: place)
                detail = nil
            } else {
                detail = Picture(image: image, part: place)
            }
            count(data.count, took: Date().timeIntervalSince(began))
        } catch {
            if task.isCancelled || error.isCancelled { return }
            if case BridgeError.server(let code, _) = error, code == "not_found" {
                problem = "Nex Bridge on the laptop is older than 5.2. Update it in Settings > Updates."
            } else {
                problem = error.localizedDescription
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func count(_ bytes: Int, took: TimeInterval) {
        let now = Date()
        counted.append((now, bytes))
        counted.removeAll { now.timeIntervalSince($0.time) > 2 }
        let sum = counted.reduce(0) { $0 + $1.bytes }
        rate = "\(Int((Double(counted.count) / 2).rounded())) pictures/s, \(Format.rate(Double(sum) / 2))"
        guard quality == .auto, counted.count >= 4 else { return }
        // Only while much is moving; a still screen waits on purpose.
        let pace = now.timeIntervalSince(counted[0].time) / Double(counted.count - 1)
        if pace > 0.35, took > 0.3, thrift < 3 {
            thrift += 1
            counted = []
        } else if pace < 0.11, thrift > 0 {
            thrift -= 1
            counted = []
        }
    }

    // MARK: Mouse and keyboard

    /// Keeps the order. While one packet is on its way the next ones gather,
    /// and of several moves in a row only the last one counts.
    func send(_ events: ScreenEvent...) {
        for event in events {
            if event.do == "move", waiting.last?.do == "move" {
                waiting[waiting.count - 1] = event
            } else if event.do == "scroll", let last = waiting.last, last.do == "scroll" {
                waiting[waiting.count - 1] = .scroll((last.dx ?? 0) + (event.dx ?? 0), (last.dy ?? 0) + (event.dy ?? 0))
            } else {
                waiting.append(event)
            }
            if event.do == "move", let x = event.x, let y = event.y { pointer = CGPoint(x: x, y: y) }
        }
        guard !sending, let connection else { return }
        sending = true
        Task {
            while !waiting.isEmpty {
                let some = Array(waiting.prefix(200))
                waiting.removeFirst(some.count)
                do {
                    let input = ScreenInput(screen: screen, events: some)
                    try await connection.call { try await $0.screenInput(input) }
                } catch {
                    waiting = []
                    if !error.isCancelled { onProblem?(error.localizedDescription) }
                }
            }
            sending = false
        }
    }

    func click(_ button: String = "left", at point: CGPoint? = nil) {
        if let point { send(.move(point)) }
        send(.down(button), .up(button))
    }

    func wake() {
        guard !waking, let connection else { return }
        waking = true
        Task {
            defer { waking = false }
            do {
                try await connection.call { try await $0.wakeScreen() }
                again()
            } catch { onProblem?(error.localizedDescription) }
        }
    }

    func loadScreens() async {
        info = try? await connection?.call { try await $0.screen() }
    }
}
