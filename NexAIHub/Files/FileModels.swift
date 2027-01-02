import Foundation

/// 5.2: every drive and folder of the laptop.
struct DiskPlaces: Codable, Hashable {
    struct Drive: Codable, Hashable, Identifiable {
        var path: String
        var name: String
        var kind: String
        var free: Int
        var total: Int

        var id: String { path }
        var used: Double { total > 0 ? 1 - Double(free) / Double(total) : 0 }
        var label: String { name.isEmpty ? LaptopPath.name(path) : "\(name) (\(LaptopPath.name(path)))" }
    }
    struct Place: Codable, Hashable, Identifiable {
        var name: String
        var path: String

        var id: String { path }
    }

    var drives: [Drive]
    var places: [Place]
}

struct DiskItem: Codable, Hashable, Identifiable {
    struct Hit: Codable, Hashable {
        var line: Int
        var text: String
    }

    var name: String
    var path: String
    var folder: Bool?
    var size: Int?
    var modified: Double?
    var hidden: Bool?
    var link: Bool?
    var secret: Bool?
    /// Only from a search in the contents.
    var hit: Hit?
    /// Only from "What takes up the space".
    var files: Int?

    var id: String { path }
    var isFolder: Bool { folder == true }
    var ending: String { (name as NSString).pathExtension.lowercased() }
}

struct DiskListing: Codable {
    var path: String
    var parent: String?
    var count: Int
    var more: Bool
    var entries: [DiskItem]
}

struct DiskInfo: Codable, Hashable {
    var name: String
    var path: String
    var folder: Bool
    var size: Int?
    var modified: Double?
    var created: Double?
    var opened: Double?
    var readOnly: Bool?
    var hidden: Bool?
    var target: String?
    var secret: Bool?
}

struct DiskText: Codable, Hashable {
    var path: String
    var text: String
    var encoding: String
    var crlf: Bool
    var modified: Double
    var size: Int
    var readOnly: Bool
}

struct DiskTextSave: Encodable {
    var path: String
    var text: String
    var encoding: String
    var crlf: Bool
    var modified: Double
    var anyway: Bool
}

struct DiskMake: Encodable {
    var folder: String
    var name: String
    var file: Bool
}

struct DiskRename: Encodable {
    var path: String
    var name: String
}

/// Work that takes longer: copying, zipping, searching.
struct DiskWorkRequest: Encodable {
    var action: String
    var paths: [String]
    var to: String?
    var name: String?
    var text: String?
    var inside: Bool?
    var forever: Bool?
    /// For "undo": what to take back.
    var step: String?
}

struct DiskWork: Codable, Hashable, Identifiable {
    var id: String
    var action: String
    var state: String
    var done: Int
    var total: Int
    var files: Int
    var name: String
    var message: String
    var results: [DiskItem]
    var largest: [DiskItem]
    var more: Bool

    var working: Bool { state == "working" }
    var share: Double? { total > 0 ? min(1, Double(done) / Double(total)) : nil }
    var title: String {
        switch action {
        case "copy": "Copying"
        case "move": "Moving"
        case "delete": "Deleting"
        case "undo": "Taking back"
        case "zip": "Zipping"
        case "unzip": "Unpacking"
        case "search": "Searching"
        default: "Looking"
        }
    }
}

/// Paths of the laptop, which has backslashes the phone does not know.
enum LaptopPath {
    static func isWindows(_ path: String) -> Bool { path.contains("\\") || path.dropFirst().first == ":" }

    static func name(_ path: String) -> String {
        let parts = path.split(whereSeparator: { $0 == "\\" || $0 == "/" })
        return parts.last.map(String.init) ?? path
    }

    static func join(_ folder: String, _ name: String) -> String {
        let slash = isWindows(folder) ? "\\" : "/"
        return folder.hasSuffix(slash) ? folder + name : folder + slash + name
    }

    /// nil for a whole drive.
    static func parent(_ path: String) -> String? {
        steps(path).dropLast().last?.path
    }

    /// Every folder on the way: "C:\", "C:\AI", "C:\AI\Projects".
    static func steps(_ path: String) -> [DiskPlaces.Place] {
        let windows = isWindows(path)
        let parts = path.split(whereSeparator: { $0 == "/" || (windows && $0 == "\\") }).map(String.init)
        var result: [DiskPlaces.Place] = []
        var at = ""
        if windows {
            guard let first = parts.first else { return [] }
            // "\\server\share" begins with the two of them.
            let share = path.hasPrefix("\\\\")
            at = share ? "\\\\" + parts.prefix(2).joined(separator: "\\") : first + "\\"
            result.append(.init(name: share ? at : first, path: at))
            for part in parts.dropFirst(share ? 2 : 1) {
                at = join(at, part)
                result.append(.init(name: part, path: at))
            }
        } else {
            at = "/"
            result.append(.init(name: "/", path: at))
            for part in parts {
                at = join(at, part)
                result.append(.init(name: part, path: at))
            }
        }
        return result
    }
}

enum DiskSort: String, CaseIterable, Identifiable {
    case name, date, size, kind
    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "Name"
        case .date: "Date"
        case .size: "Size"
        case .kind: "Kind"
        }
    }

    /// Each in the direction one expects: newest and largest first.
    static func sorted(_ items: [DiskItem], by sort: DiskSort, reversed: Bool, foldersFirst: Bool) -> [DiskItem] {
        func before(_ a: DiskItem, _ b: DiskItem) -> Bool {
            let names = a.name.localizedStandardCompare(b.name)
            switch sort {
            case .name: break
            case .date: if a.modified != b.modified { return (a.modified ?? 0) > (b.modified ?? 0) }
            case .size: if a.size != b.size { return (a.size ?? -1) > (b.size ?? -1) }
            case .kind: if a.ending != b.ending { return a.ending < b.ending }
            }
            return names == .orderedAscending
        }
        let all = items.sorted { reversed ? before($1, $0) : before($0, $1) }
        return foldersFirst ? all.filter(\.isFolder) + all.filter { !$0.isFolder } : all
    }
}

extension BridgeClient {
    func diskPlaces() async throws -> DiskPlaces {
        try await send(DiskPlaces.self, method: "GET", path: "/v1/files/places")
    }
    func diskList(_ path: String) async throws -> DiskListing {
        try await send(DiskListing.self, method: "GET", path: "/v1/files/list?path=\(Self.escape(path))",
                       timeoutOverride: 40)
    }
    func diskInfo(_ path: String) async throws -> DiskInfo {
        try await send(DiskInfo.self, method: "GET", path: "/v1/files/info?path=\(Self.escape(path))")
    }
    func diskDownload(_ path: String) async throws -> URL {
        try await download("/v1/files/content?path=\(Self.escape(path))", name: LaptopPath.name(path))
    }
    func diskText(_ path: String) async throws -> DiskText {
        try await send(DiskText.self, method: "GET", path: "/v1/files/text?path=\(Self.escape(path))")
    }
    func diskSave(_ request: DiskTextSave) async throws -> DiskText {
        try await send(DiskText.self, method: "PUT", path: "/v1/files/text", requestBody: try body(request),
                       timeoutOverride: 60)
    }
    func diskMake(_ request: DiskMake) async throws -> DiskInfo {
        try await send(DiskInfo.self, method: "POST", path: "/v1/files/make", requestBody: try body(request))
    }
    func diskRename(_ request: DiskRename) async throws -> DiskInfo {
        try await send(DiskInfo.self, method: "POST", path: "/v1/files/rename", requestBody: try body(request))
    }
    func diskOpen(_ path: String) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/files/open",
                       requestBody: try body(FolderRequest(path: path)))
    }
    func diskUpload(_ file: URL, name: String, to folder: String) async throws -> DiskInfo {
        guard var request = makeRequest(method: "POST",
                                        path: "/v1/files/upload?path=\(Self.escape(folder))&name=\(Self.escape(name))",
                                        timeoutOverride: 600) else { throw BridgeError.offline }
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await session.upload(for: request, fromFile: file)
            try Self.check(response, data)
            return try BridgeJSON.decoder.decode(DiskInfo.self, from: data)
        } catch {
            throw mapError(error)
        }
    }
    func diskStart(_ request: DiskWorkRequest) async throws -> DiskWork {
        try await send(DiskWork.self, method: "POST", path: "/v1/files/work", requestBody: try body(request))
    }
    func diskWork(_ id: String) async throws -> DiskWork {
        try await send(DiskWork.self, method: "GET", path: "/v1/files/work/\(id)")
    }
    func diskStop(_ id: String) async throws {
        _ = try await send(OkResponse.self, method: "POST", path: "/v1/files/work/\(id)/cancel")
    }
}
