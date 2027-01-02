import Foundation

/// Shared JSON coding settings for the bridge contract:
/// snake_case keys, Unix seconds for dates (BRIDGE_API.md section 1).
enum BridgeJSON {
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
}

// MARK: - Discovery and pairing

struct PingInfo: Codable, Hashable {
    var app: String
    var version: String
    var name: String
    var pairing: Bool
}

struct PairAddress: Codable, Hashable {
    /// "lan", "tailscale" or "tailscale_dns"
    var kind: String
    var host: String
    /// 5.5: how this address is used. Without them it is plain http on the
    /// bridge's own port.
    var port: Int?
    var scheme: String?
    /// The laptop's own certificate, SHA-256.
    var fp: String?
}

/// How phones get to the laptop (5.5).
struct LaptopAccess: Codable, Equatable {
    struct Home: Codable, Equatable {
        var on: Bool
        /// The laptop is listening on the home network.
        var ready: Bool
        /// Windows' firewall lets the phone through.
        var allowed: Bool
    }
    struct Tailscale: Codable, Equatable {
        var installed: Bool
        var connected: Bool
        var keep: Bool
        var message: String
    }
    var home: Home
    var tailscale: Tailscale
    var addresses: [PairAddress]
}
struct LaptopAccessChange: Encodable {
    var home: Bool?
    var tailscaleKeep: Bool?
}

struct PairResponse: Codable, Hashable {
    var token: String
    var name: String
    var port: Int
    var addresses: [PairAddress]
}

struct PairRequest: Encodable {
    var pin: String
    var device: String
}

// MARK: - Status and system

struct LoadedModelRef: Codable, Hashable {
    var key: String
    var contextLength: Int?
}

/// The model server block of /v1/status. Since M19 the bridge always
/// talks OpenAI protocol to 127.0.0.1:8080 (Basalt or llama-server);
/// the wire key is kept as "lmstudio" for compatibility.
struct LmStudioInfo: Codable, Hashable {
    var reachable: Bool
    var url: String?
    /// Which engine the bridge talks to: "lmstudio" or "llamacpp" (M12).
    var engine: String?
    var loaded: [LoadedModelRef]?
}

struct KeepAwakeState: Codable, Hashable {
    var enabled: Bool
    var active: Bool
    var reason: String?
}

struct StatusInfo: Codable, Hashable {
    var version: String
    var name: String
    var uptimeS: Double?
    var fake: Bool?
    var lmstudio: LmStudioInfo?
    var keepAwake: KeepAwakeState?
    var jobsRunning: Int?
    // M17: the public address the phone should use, the bind host, and
    // plain-word issues (empty list / absent = nothing wrong).
    var publicUrl: String?
    var bindHost: String?
    var issues: [String]?
    // M19: the free terminal is off unless the owner turned it on.
    var terminalEnabled: Bool?
    /// 5.1: how many terminals have a command running.
    var terminalsBusy: Int?
    // M21 bug 1: creating/editing saved commands needs the terminal
    // switch or commands_editable (both laptop-side, default off).
    var commandsEditable: Bool?
    // M21 bug 3: how this bridge copy was started (before login or
    // after) and whether the scheduled task is installed.
    var startup: StartupInfo?
    /// 4.0: false when the bridge runs without a signed-in desktop.
    var desktop: Bool?
    /// 5.4: "look" when this device may not change anything.
    var rights: String?
}

/// M21 bug 3: /v1/status "startup" block.
struct StartupInfo: Codable, Hashable {
    /// "scheduled-task", "startup-folder" or "unknown".
    var mode: String?
    var taskInstalled: Bool?
    var description: String?
}

struct GpuSample: Codable, Hashable {
    var name: String?
    var utilPct: Double?
    var vramUsedMb: Double?
    var vramTotalMb: Double?
    var tempC: Double?
    var powerW: Double?
    /// 4.5
    var clockMhz: Double?
    /// "heat", "power" or nil.
    var slowedBy: String?
}

struct BatterySample: Codable, Hashable {
    var percent: Double?
    var charging: Bool?
    var onAc: Bool?
    /// 4.5: only on battery, when Windows knows it.
    var minutesLeft: Int?
}

/// Bytes per second.
struct NetworkSample: Codable, Hashable {
    var downBps: Double?
    var upBps: Double?
}

struct DiskActivity: Codable, Hashable {
    var readBps: Double?
    var writeBps: Double?
}

struct SystemSample: Codable, Hashable, Identifiable {
    var t: Double?
    var gpu: GpuSample?
    var cpuPct: Double?
    /// 4.1: the whole processor chip; nil when the laptop has no meter.
    var cpuPowerW: Double?
    var ramUsedMb: Double?
    var ramTotalMb: Double?
    /// M19: available RAM (the number the Stats screen leads with).
    var ramAvailableMb: Double?
    var battery: BatterySample?
    var disk: DiskSample?
    /// 4.5
    var net: NetworkSample?
    var diskIo: DiskActivity?
    /// How long the laptop is on; only in the newest sample.
    var uptimeS: Double?
    /// 6.0: what the model does; only in the newest sample.
    var model: ModelLive?

    /// Graphics card and processor together.
    var powerW: Double? {
        guard gpu?.powerW != nil || cpuPowerW != nil else { return nil }
        return (gpu?.powerW ?? 0) + (cpuPowerW ?? 0)
    }

    var id: Double { t ?? 0 }
}

struct SystemHistoryResponse: Codable, Hashable {
    var samples: [SystemSample]
}

// MARK: - Services (M19, M21 states)

/// M21: the interesting bits of a service's health answer when it has
/// one (Basalt's /health carries these).
struct ServiceHealthDetails: Codable, Hashable {
    var model: String?
    var maxContext: Int?
    var loaded: Bool?
    var loading: Bool?
    var percent: Double?
    var service: String?
}

struct ServiceInfo: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var running: Bool
    var port: Int?
    var pid: Int?
    var uptimeS: Double?
    /// "bridge" (started by the bridge), "external" or nil.
    var startedBy: String?
    var controllable: Bool
    var restartWarning: String?
    var stopWarning: String?
    var logTail: [String]?
    // M21 bug 5: card state — "stopped" / "starting" / "loading" /
    // "ready" / "crashed" — plus how long the current attempt has been
    // running (seconds; nil when not applicable). Optional so a
    // pre-M21 bridge still decodes.
    var state: String?
    var stateElapsedS: Double?
    // M21 bug 7: status-only cards (Tailscale, ...) show no buttons.
    var statusOnly: Bool?
    /// Which buttons the app may show: any of "start"/"stop"/"restart".
    var actions: [String]?
    /// M21: true when the service has a log file configured (the
    /// full-screen log viewer is offered for it).
    var hasLog: Bool?
    /// M21: health-answer details when the service has a health_url.
    var details: ServiceHealthDetails?
    /// M21: a plain-word note from the last action (e.g. "started but
    /// it is not answering yet; the card shows its state").
    var note: String?
}

struct ModelPage: Codable, Hashable {
    var url: String
}

struct ServiceListResponse: Codable, Hashable {
    var services: [ServiceInfo]
    var configError: String?
}

/// One conflicting service named by a 409 answer.
struct ServiceConflictRef: Codable, Hashable {
    var id: String
    var name: String
}

/// Full 409 body: the conflict list and port live in extra keys that
/// BridgeErrorResponse does not carry, so the client decodes this shape.
struct ServiceConflictPayload: Codable, Hashable {
    var error: String
    var message: String?
    var conflicts: [ServiceConflictRef]?
    var port: Int?
}

struct ServiceActionRequest: Encodable {
    var stopConflicts: Bool
}

/// Answer of POST /v1/services/<id>/(start|stop|restart).
struct ServiceActionResult: Codable, Hashable {
    var ok: Bool?
    var already: Bool?
    var restarted: Bool?
    var wasRunning: Bool?
    var message: String?
    var note: String?
    var service: ServiceInfo?

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ok = try values.decodeIfPresent(Bool.self, forKey: .ok)
        already = try values.decodeIfPresent(Bool.self, forKey: .already)
        restarted = try values.decodeIfPresent(Bool.self, forKey: .restarted)
        wasRunning = try values.decodeIfPresent(Bool.self, forKey: .wasRunning)
        message = try values.decodeIfPresent(String.self, forKey: .message)
        note = try values.decodeIfPresent(String.self, forKey: .note)
        // Before 4.5 the bridge sent an empty object here after its own
        // restart, and the app then said the restart had failed.
        service = try? values.decodeIfPresent(ServiceInfo.self, forKey: .service)
    }
}

// MARK: - Saved commands (M19)

struct CommandInfo: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    /// M20: the command text (and working directory) travel with the
    /// list so the phone can edit commands (BRIDGE_API.md section 7).
    /// Optional so a pre-M20 bridge still decodes.
    var command: String?
    var cwd: String?
    var confirm: Bool
    var timeoutS: Int
}

struct CommandListResponse: Codable, Hashable {
    var commands: [CommandInfo]
    var configError: String?
    /// M21 bug 1: false when both laptop switches are off — the app
    /// then hides the command editor. Absent on a pre-M21 bridge.
    var commandsEditable: Bool?
}

struct CommandRunRequest: Encodable {
    var timeoutS: Int?
}

/// Answer of a saved command or a terminal command (same shape).
struct ShellResult: Codable, Hashable, Identifiable {
    var ok: Bool
    var exitCode: Int?
    var output: String?
    var truncated: Bool?
    var timedOut: Bool?
    var seconds: Double?
    /// Only set by saved commands.
    var name: String?
    var id: String?
}

struct TerminalRequest: Encodable {
    var command: String
    var timeoutS: Int?
}

// MARK: - Model speed from the Basalt log (M19)

struct ModelSpeedSample: Codable, Hashable, Identifiable {
    var t: Double?
    /// Prompt reading speed (pp=...t/s).
    var ppTps: Double?
    /// Generation speed (tg=...t/s).
    var tgTps: Double?
    /// Drafts accepted (acc=..%).
    var accPct: Double?
    var promptTokens: Int?
    var outputTokens: Int?

    var id: Double { t ?? 0 }
}

struct ModelSpeedResponse: Codable, Hashable {
    var latest: ModelSpeedSample?
    var history: [ModelSpeedSample]
    var log: String?
}

// MARK: - Chat jobs

struct ChatContentPart: Codable, Hashable {
    struct ImageURL: Codable, Hashable {
        var url: String
    }

    enum Kind: String, Codable {
        case text
        case imageURL = "image_url"
    }

    var type: Kind
    var text: String?
    var imageURL: ImageURL?
}

/// A message body: either a plain string or an array of content parts.
enum ChatMessageContent: Codable, Hashable {
    case text(String)
    case parts([ChatContentPart])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) {
            self = .text(s)
        } else {
            self = .parts(try container.decode([ChatContentPart].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .parts(let p): try container.encode(p)
        }
    }

    /// Only the words.
    var plainText: String {
        switch self {
        case .text(let text): text
        case .parts(let parts): parts.compactMap(\.text).joined(separator: "\n\n")
        }
    }
}

struct ChatRequestMessage: Codable, Hashable {
    var role: String
    var content: ChatMessageContent
}

struct ChatJobCreateRequest: Encodable {
    var model: String?
    var messages: [ChatRequestMessage]
    var params: GenerationParams?
    var conversationId: String?
    var messageId: String?
    /// 4.3: lets the model make files in this chat's folder.
    var chatId: String?
    var tools: ChatToolsRequest?
}

struct ChatJobCreated: Codable, Hashable {
    var jobId: String
}

struct JobDelta: Codable, Hashable {
    var i: Int
    var c: String?
    var r: String?
    /// 4.3: a step instead of text.
    var e: ChatStep?
}

/// Times are fractional milliseconds. As Int they failed to decode, and
/// the whole event was dropped.
struct JobStatsPayload: Codable, Hashable {
    var ttftMs: Double?
    var tokens: Int?
    var tokensPerS: Double?
    var elapsedMs: Double?
}

struct JobDoneStats: Codable, Hashable {
    var promptTokens: Int?
    var completionTokens: Int?
    var ttftMs: Double?
    var tokensPerS: Double?
    var totalMs: Double?
    var tokensEstimated: Bool?
    var contextTokens: Int?
}

struct JobDonePayload: Codable, Hashable {
    var state: String
    var finishReason: String?
    var stats: JobDoneStats?
}

struct JobErrorPayload: Codable, Hashable {
    var message: String
}

struct JobInfo: Codable, Identifiable, Hashable {
    var id: String
    var state: String
    var content: String?
    var reasoning: String?
    var stats: JobDoneStats?
    var error: String?
    var model: String?
    var created: Double?
}

struct JobListResponse: Codable, Hashable {
    var jobs: [JobInfo]
}

// MARK: - Keep awake

struct KeepAwakeRequest: Encodable {
    var enabled: Bool
}

// MARK: - Errors

struct BridgeErrorResponse: Codable, Hashable {
    var error: String
    var message: String?
}

struct OkResponse: Codable, Hashable {
    var ok: Bool
}

// MARK: - Command management (M20)

/// Body of POST /v1/commands. `id` is optional (slugified from the
/// name); duplicate ids get a -2 suffix on the laptop.
struct CommandCreateRequest: Encodable {
    var name: String
    var command: String
    var id: String?
    var cwd: String?
    var timeoutS: Int?
    var confirm: Bool?
}

/// Body of PUT /v1/commands/{id}: every field optional, only the
/// provided ones change.
struct CommandUpdateRequest: Encodable {
    var name: String?
    var command: String?
    var cwd: String?
    var timeoutS: Int?
    var confirm: Bool?
}

/// {"command": {...}} wrapper of POST/PUT /v1/commands.
struct CommandResponse: Codable, Hashable {
    var command: CommandInfo
}

struct CommandRemovedResponse: Codable, Hashable {
    var ok: Bool
    var removed: String
}

/// One recent saved-command run (GET /v1/commands/history, newest
/// first, max 50). Only a short output head travels to the phone.
struct CommandHistoryEntry: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var at: Double
    var ok: Bool
    var exitCode: Int?
    var seconds: Double?
    var outputHead: String?

    /// The wire `id` is the command id (not unique); ForEach keys on this.
    var entryId: String { "\(id)-\(Int(at))" }
}

struct CommandHistoryResponse: Codable, Hashable {
    var history: [CommandHistoryEntry]
}

// MARK: - Laptop power (M20)

struct PowerInfo: Codable, Hashable {
    var systemUptimeS: Double?
    var supported: Bool
    var actions: [String]
    /// M21 bug 4: plain words about what "sleep" does on this laptop —
    /// the phone cannot wake it, and whether Windows might hibernate
    /// instead. Shown in the confirmation before it happens.
    var sleepNote: String?
    /// 5.1: what waits for its time.
    var pending: PendingPower?
}
struct PendingPower: Codable, Hashable {
    var action: String
    var at: Double
}

struct PowerRequest: Encodable {
    var action: String
    var delayS: Int?
    var dryRun: Bool?
}

struct PowerCancelRequest: Encodable {
    var dryRun: Bool
}

/// Answer of POST /v1/power and /v1/power/cancel. `ok` false carries
/// the reason in `message` (unknown action, nothing to cancel, ...).
struct PowerResult: Codable, Hashable {
    var ok: Bool
    var dryRun: Bool?
    var action: String?
    var command: String?
    var message: String?
    var exitCode: Int?
}

// MARK: - Schedules (M20)

struct ScheduleInfo: Codable, Hashable, Identifiable {
    var id: String
    var commandId: String
    /// Resolved on the laptop; null when the command was deleted.
    var commandName: String?
    /// "interval", "daily" or "weekly".
    var mode: String
    var everyMinutes: Int?
    /// 0 (Sunday) .. 6 (Saturday) for weekly schedules.
    var day: Int?
    /// "HH:MM" (24 h) for daily/weekly schedules.
    var at: String?
    var enabled: Bool
    var lastRun: Double?
    var lastOk: Bool?
    var lastExit: Int?
    var nextRun: Double?
    var missingCommand: Bool?
}

struct ScheduleListResponse: Codable, Hashable {
    var schedules: [ScheduleInfo]
    var configError: String?
}

struct ScheduleCreateRequest: Encodable {
    var commandId: String
    var mode: String
    var everyMinutes: Int?
    var day: Int?
    var at: String?
    var enabled: Bool?
}

struct ScheduleToggleRequest: Encodable {
    var enabled: Bool
}

/// {"schedule": {...}} wrapper of POST /v1/schedules and .../toggle.
struct ScheduleResponse: Codable, Hashable {
    var schedule: ScheduleInfo
}

struct ScheduleRemovedResponse: Codable, Hashable {
    var ok: Bool
    var removed: String
}

// MARK: - Events stream (M20)

/// One service in the /v1/events snapshot (slimmer than ServiceInfo).
struct EventServiceState: Codable, Hashable {
    var id: String
    var name: String
    var running: Bool
    var pid: Int?
}

/// The first frame of GET /v1/events: everything the app needs to
/// prime its state without extra requests.
struct EventSnapshot: Codable, Hashable {
    var services: [EventServiceState]
    var battery: BatterySample?
}

/// A watched service changed its running state.
struct ServiceStateEvent: Codable, Hashable {
    var id: String
    var name: String
    var running: Bool
    var pid: Int?
    /// M21: the card state at the moment of the change (e.g. "loading"
    /// when Basalt's port opens before the model is loaded).
    var state: String?
}

/// A battery threshold crossing. `why` is one of "plugged_in",
/// "on_battery", "low_battery", "charging_resumed".
struct BatteryEvent: Codable, Hashable {
    var percent: Double?
    var charging: Bool?
    var onAc: Bool?
    var why: String
}

/// A scheduled command finished on the laptop.
struct ScheduleRunEvent: Codable, Hashable {
    var id: String
    var commandId: String
    var commandName: String?
    var ok: Bool
    var exitCode: Int?
    var seconds: Double?
}

/// One frame of the /v1/events stream (BRIDGE_API.md section 15).
enum BridgeEvent: Equatable {
    case snapshot(EventSnapshot)
    case serviceState(ServiceStateEvent)
    case battery(BatteryEvent)
    case scheduleRun(ScheduleRunEvent)
    /// M21 phase 3: the watchdog restarted a service automatically.
    case watchdog(WatchdogEvent)
    /// M21 phase 3: available RAM dropped under the limit.
    case ramLow(RamLowEvent)
    /// 4.0: the GPU is hot or the disk is nearly full.
    case alert(AlertEvent)
    /// 5.1: a long command in a terminal has ended.
    case terminalDone(TerminalDoneEvent)
    /// 5.1: a terminal was opened, closed or has ended.
    case terminals
    /// 5.1: an automation ran.
    case automation(AutomationEvent)
    /// 6.1: the laptop sent files to this device.
    case sent(SentEvent)
}

// MARK: - 5.1 terminals

struct TerminalShell: Codable, Hashable, Identifiable {
    var id: String
    var name: String
}
struct TerminalProgress: Codable, Hashable {
    /// 1 = a percentage, 2 = an error, 3 = no end in sight, 4 = paused.
    var state: Int
    var percent: Int
}
struct TerminalRun: Codable, Hashable, Identifiable {
    var command: String
    var exitCode: Int
    var seconds: Double
    var at: Double?
    var cwd: String?
    var shell: String?
    var id: String { "\(at ?? 0) \(command)" }
}
/// One terminal on the laptop.
struct TerminalInfo: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var color: String
    var shell: String
    var shellName: String
    var title: String
    var cwd: String
    var running: Bool
    var exitCode: Int?
    var created: Double
    var lastOutput: Double
    var cols: Int
    var rows: Int
    var end: Int
    var busy: Bool
    var marks: Bool
    var command: String?
    var commandS: Double?
    var lastCommand: TerminalRun?
    var commands: Int
    var progress: TerminalProgress?
    var bells: Int
    var notify: Bool
    var watching: Int

    /// The own name, else the folder, else the shell.
    var label: String {
        if !name.isEmpty { return name }
        if busy, let command, let first = command.split(separator: " ").first { return String(first) }
        let folder = cwd.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return folder.isEmpty ? shellName : folder
    }
}
struct TerminalList: Codable, Hashable {
    var terminals: [TerminalInfo]
    var shells: [TerminalShell]
    var most: Int
    var home: String
}
struct TerminalReply: Codable, Hashable {
    var terminal: TerminalInfo
}
struct TerminalHistory: Codable, Hashable {
    var commands: [TerminalRun]
}
struct TerminalUpload: Codable, Hashable {
    var path: String
    var name: String
}
struct TerminalOpenRequest: Encodable {
    var shell: String?
    var name: String?
    var color: String?
    var cwd: String?
    var command: String?
    var cols: Int
    var rows: Int
}
struct TerminalChangeRequest: Encodable {
    var name: String?
    var color: String?
    var notify: Bool?
}
struct AutomationEvent: Codable, Hashable {
    var id: String?
    var ok: Bool
    var message: String
}
struct TerminalDoneEvent: Codable, Hashable {
    var id: String
    var name: String
    var command: String
    var exitCode: Int
    var seconds: Double
    var watching: Int
}
/// What the stream of one terminal says.
enum TerminalStreamEvent {
    /// Forget everything; these switches were on already.
    case reset(String, end: Int)
    case text(String, end: Int)
    case state(TerminalInfo)
    /// The terminal has ended and everything was sent.
    case over(TerminalInfo)
}
struct TerminalChunk: Codable, Hashable {
    var d: String
    var end: Int
}

// MARK: - M21 phase 2 (streaming terminal, log viewer, backup)

/// A loose JSON value: backup files carry the raw services/commands/
/// schedules entries verbatim, so the app never has to model every
/// field of every entry (and an import round-trips exactly).
indirect enum JSONValue: Codable, Hashable {
    case string(String)
    case int(Int)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let b = try? container.decode(Bool.self) { self = .bool(b); return }
        if let i = try? container.decode(Int.self) { self = .int(i); return }
        if let n = try? container.decode(Double.self) { self = .number(n); return }
        if let s = try? container.decode(String.self) { self = .string(s); return }
        if let a = try? container.decode([JSONValue].self) { self = .array(a); return }
        if let o = try? container.decode([String: JSONValue].self) {
            self = .object(o)
            return
        }
        self = .null
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }
}

/// POST /v1/terminal/run: the job started; poll for its output.
struct TerminalRunResponse: Codable, Hashable {
    // jobId, not jobID: .convertFromSnakeCase turns job_id into jobId.
    var jobId: String
    var state: String
}

/// GET /v1/terminal/run/{id}: everything produced since `after`.
struct TerminalOutput: Codable, Hashable {
    // jobId, not jobID: .convertFromSnakeCase turns job_id into jobId.
    var jobId: String
    var command: String
    /// "running" or "done".
    var state: String
    var output: String
    var total: Int
    var exitCode: Int?
    var timedOut: Bool?
    var cancelled: Bool?
    var seconds: Double?
}

struct TerminalCancelResponse: Codable, Hashable {
    var ok: Bool
    var cancelled: Bool
    var state: String
}

/// GET /v1/services/{id}/log: the log viewer's tail source.
struct ServiceLogResponse: Codable, Hashable {
    var id: String
    var name: String
    var log: String?
    var lines: [String]
    var truncated: Bool
}

/// GET /v1/backup/export / POST /v1/backup/import (M21 phase 2):
/// services + commands + schedules as one backup file.
struct BackupFile: Codable, Hashable {
    var kind: String?
    var version: Int?
    var exported: String?
    var services: [JSONValue]?
    var commands: [JSONValue]?
    var schedules: [JSONValue]?
}

struct BackupImportResult: Codable, Hashable {
    var ok: Bool
    var written: [String: Int]?
    var message: String?
}

// MARK: - M21 phase 3 (speed test, watchdog, ntfy, processes, security)

/// One speed-test run (GET /v1/speedtest history entry).
struct SpeedTestEntry: Codable, Hashable, Identifiable {
    var t: Double?
    var ok: Bool?
    var model: String?
    var ttftMs: Double?
    var promptTps: Double?
    var genTps: Double?
    var promptTokens: Int?
    var completionTokens: Int?
    /// "wall" or "metrics" — where the numbers came from.
    var source: String?
    var prompt: String?

    var id: Double { t ?? 0 }
}

/// The slowdown warning: generation speed clearly below the usual
/// value (a Basalt restart usually fixes it).
struct SpeedTestSlowdown: Codable, Hashable {
    var ratio: Double?
    var latestTps: Double?
    var baselineTps: Double?
    var message: String?
    var suggestRestart: Bool?
}

struct SpeedTestDaily: Codable, Hashable {
    var enabled: Bool = false
    var at: String = ""
}

struct SpeedTestState: Codable, Hashable {
    var running: Bool = false
    var latest: SpeedTestEntry?
    var error: String?
    var history: [SpeedTestEntry] = []
    var baselineTps: Double?
    var baselineRuns: Int?
    var slowdown: SpeedTestSlowdown?
    var prompt: String?
    var maxTokens: Int?
    var daily: SpeedTestDaily?
}

struct SpeedTestRunRequest: Encodable {
    var prompt: String?
    var maxTokens: Int?
}

struct SpeedTestRunResult: Codable, Hashable {
    var ok: Bool
    var running: Bool?
    var message: String?
}

struct SpeedTestDailyRequest: Encodable {
    var enabled: Bool
    var at: String
}

struct SpeedTestDailyResult: Codable, Hashable {
    var ok: Bool
    var daily: SpeedTestDaily?
}

/// One watchdog rule (per service, laptop-side).
struct WatchdogServiceRule: Codable, Hashable {
    var enabled: Bool = true
    var maxRestartsPerHour: Int = 3
}

struct WatchdogSettings: Codable, Hashable {
    var enabled: Bool = false
    var services: [String: WatchdogServiceRule] = [:]
    var ramAlertMb: Int = 1024
    var gpuAlertC: Int?
    var diskAlertGb: Int?
}

struct WatchdogUpdateRequest: Encodable {
    var enabled: Bool?
    var services: [String: WatchdogServiceRule]?
    var ramAlertMb: Int?
    var gpuAlertC: Int?
    var diskAlertGb: Int?
}

/// ntfy push state. The topic acts like a password: it lives in the
/// laptop config and is shown here only so the owner can subscribe
/// the ntfy app to it.
struct NtfyState: Codable, Hashable {
    var enabled: Bool = false
    var topic: String = ""
    var configured: Bool = false
    var honesty: String?
}

struct NtfyToggleRequest: Encodable {
    var enabled: Bool
}

struct NtfyTestResult: Codable, Hashable {
    var ok: Bool
    var message: String?
}

struct ProcessEntry: Codable, Hashable, Identifiable {
    var pid: Int
    var name: String
    var ramMb: Double
    var cpuPct: Double
    /// 5.1: what a Python or a console is there for, and whose it is.
    var what: String?
    var service: String?

    var id: Int { pid }
}

struct GpuProcessEntry: Codable, Hashable, Identifiable {
    var pid: Int
    var name: String
    /// Nil when Windows does not say.
    var vramMb: Double?

    var id: Int { pid }
}

struct ProcessesResponse: Codable, Hashable {
    var processes: [ProcessEntry] = []
    var gpu: [GpuProcessEntry] = []
    var supported: Bool = false
}

struct ProcessEndRequest: Encodable {
    var pid: Int
}

struct ProcessEndResult: Codable, Hashable {
    var ok: Bool
    var pid: Int?
    var message: String?
}

/// One paired device (GET /v1/security/devices). The full token hash
/// never leaves the laptop — `id` is a 12-char prefix used to address
/// the device.
struct SecurityDevice: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var ip: String?
    var created: Double?
    var lastUsed: Double?
    var expires: Double?
    /// True for the device this request came from.
    var current: Bool = false
    /// 5.4: "all" or "look".
    var rights: String?

    var onlyLooks: Bool { rights == "look" }
}

struct DeviceRights: Encodable { var rights: String }

/// What a device did on the laptop (5.4).
struct DeviceDeed: Codable, Hashable, Identifiable {
    var t: Double
    var first: Double
    var device: String
    var ip: String
    var text: String
    var ok: Bool
    var count: Int

    var id: String { "\(first) \(device) \(text) \(ok)" }
}

struct DeviceDeeds: Codable { var deeds: [DeviceDeed] }

struct SecurityDevicesResponse: Codable, Hashable {
    var devices: [SecurityDevice] = []
}

struct SecurityRemoveResult: Codable, Hashable {
    var ok: Bool
    var removed: String?
    var message: String?
}

/// The rotate-token answer. `token` is this device's fresh token —
/// the only place it exists; every other device must pair again.
struct SecurityRotateResult: Codable, Hashable {
    var ok: Bool
    var token: String?
    var removed: Int?
    var message: String?
}

/// A watchdog restart alert on the events stream (M21 phase 3).
struct WatchdogEvent: Codable, Hashable {
    var id: String
    var message: String
}

/// The "available RAM is under the limit" alert on the events stream.
struct RamLowEvent: Codable, Hashable {
    var ramAvailableMb: Double
    var thresholdMb: Int?
}

// MARK: - 4.0: stack, timeline, usage, checkup, update, laptop controls

struct StackStep: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    /// pending, working, done, failed or skipped.
    var state: String
    var message: String?
}

struct StackOption: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var port: Int?
    var included: Bool
}

/// GET /v1/stack: the "start everything" run and what belongs to it.
struct StackState: Codable, Hashable {
    var running: Bool
    var action: String?
    var steps: [StackStep]
    var finished: Double?
    var ok: Bool?
    var services: [StackOption]
}

struct StackSelection: Encodable {
    var services: [String]
}

struct TimelineEvent: Codable, Hashable, Identifiable {
    var n: Int
    var t: Double
    var kind: String
    /// info, good, warn or bad.
    var level: String
    var text: String

    var id: Int { n }
}

struct TimelineResponse: Codable, Hashable {
    var events: [TimelineEvent]
}

struct UsageDay: Codable, Hashable, Identifiable {
    /// "2026-12-22"
    var day: String
    var requests: Int
    var promptTokens: Int
    var outputTokens: Int
    var gpuWh: Double
    /// 4.1; nil from an older bridge.
    var cpuWh: Double?
    var avgTps: Double?
    // 5.4
    var onS: Double?
    var batteryS: Double?
    var maxTempC: Double?
    var downBytes: Double?
    var upBytes: Double?

    var id: String { day }
}

struct UsageResponse: Codable, Hashable {
    var days: [UsageDay]
}

/// Something the app can do with one tap to clear a check.
struct CheckFix: Codable, Hashable {
    /// "service" or "stack".
    var kind: String
    var id: String?
    var action: String?
}

struct CheckItem: Codable, Hashable, Identifiable {
    var id: String
    /// bad, warn or ok.
    var level: String
    var title: String
    var detail: String
    var fix: CheckFix?
}

struct CheckupResponse: Codable, Hashable {
    var t: Double
    var checks: [CheckItem]
}

struct UpdateReport: Codable, Hashable {
    var title: String
    var url: String?
}

/// One thing that can be updated: basalt, hermes or bridge.
struct UpdateComponent: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var current: String?
    var latest: String?
    /// current, available, unknown or missing.
    var state: String
    var detail: String
    var notes: String
    var url: String?
    var size: Int?
    /// Open bug reports that name the new version.
    var reports: [UpdateReport]
}

struct UpdateStep: Codable, Hashable, Identifiable {
    var id: String
    var component: String
    var title: String
    /// pending, working, done, failed or skipped.
    var state: String
    var message: String
    /// 0 to 1 when the step can tell.
    var progress: Double?
}

struct UpdateJob: Codable, Hashable {
    var running: Bool
    var ids: [String]
    var steps: [UpdateStep]
    var canCancel: Bool
    var finished: Double?
    var ok: Bool?
    var message: String

    /// The whole job as one number for the progress bar.
    var progress: Double {
        guard !steps.isEmpty else { return running ? 0 : 1 }
        let done = steps.reduce(0.0) { sum, step in
            switch step.state {
            case "pending": sum
            case "working": sum + min(1, max(0, step.progress ?? 0.3))
            default: sum + 1
            }
        }
        return done / Double(steps.count)
    }

    var currentStep: UpdateStep? { steps.first { $0.state == "working" } }
}

struct UpdatesState: Codable, Hashable {
    var checking: Bool
    var checkedAt: Double?
    var components: [UpdateComponent]
    var job: UpdateJob?

    var available: [UpdateComponent] { components.filter { $0.state == "available" } }
}

struct UpdatesRunRequest: Encodable {
    var ids: [String]
}

struct QuickRequest: Encodable {
    var action: String
}

/// Answer of /v1/quick and POST /v1/clipboard.
struct QuickResult: Codable, Hashable {
    var ok: Bool
    var message: String?
}

struct ClipboardText: Codable, Hashable {
    var ok: Bool
    var text: String
    var message: String?
}

struct ClipboardRequest: Encodable {
    var text: String
}

struct InviteRequest: Encodable {
    var name: String
    var rights: String?
}

struct InviteResult: Codable, Hashable {
    var token: String
    var name: String
}

struct DiskSample: Codable, Hashable {
    var freeGb: Double?
    var totalGb: Double?
}

/// A heat or disk alert on the events stream.
struct AlertEvent: Codable, Hashable {
    var kind: String
    var message: String
}

/// The laptop sent files to this device.
struct SentEvent: Codable, Hashable {
    var count: Int
    var name: String
}

struct EmptyBody: Encodable {}
