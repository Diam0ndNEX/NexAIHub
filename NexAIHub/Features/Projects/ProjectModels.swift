import Foundation

struct ProjectInfo: Codable, Hashable, Identifiable {
    struct Commit: Codable, Hashable, Identifiable {
        var id: String
        var author: String
        var t: Double
        var message: String
        var refs: String
    }
    struct Change: Codable, Hashable, Identifiable {
        var path: String
        var from: String?
        var what: String
        var staged: Bool

        var id: String { path }
    }
    struct Aside: Codable, Hashable, Identifiable {
        var id: Int
        var t: Double
        var message: String
    }

    var id: String
    var name: String
    var path: String
    var branch: String?
    var upstream: Bool?
    var ahead: Int?
    var behind: Int?
    var changes: Int?
    var conflicts: Int?
    var last: Commit?
    /// "owner/name", when it is on GitHub.
    var github: String?
    var problem: String?
    // Only when one project is opened:
    var files: [Change]?
    var commits: [Commit]?
    var branches: [String]?
    var aside: [Aside]?
    /// What the last action did.
    var message: String?
}

struct ProjectList: Codable {
    var projects: [ProjectInfo]
    var folders: [String]
    var git: Bool
    var gh: Bool
}

struct ProjectText: Codable {
    var text: String
    var more: Bool
}

struct ProjectAction: Encodable {
    var action: String
    var message: String?
    var files: [String]?
    var branch: String?
    var new: Bool?
    var aside: Int?
}

struct ProjectBuild: Codable, Hashable, Identifiable {
    var id: Int
    var title: String?
    var workflow: String?
    var branch: String?
    var event: String?
    var state: String
    var started: Double?
    var updated: Double?
    var url: String?

    var active: Bool { state == "working" || state == "waiting" }
}

struct ProjectBuilds: Codable {
    struct Workflow: Codable, Hashable, Identifiable {
        var id: Int
        var name: String
    }

    var builds: [ProjectBuild]
    var workflows: [Workflow]
}

struct ProjectBuildDetail: Codable {
    struct Step: Codable, Hashable {
        var name: String
        var state: String
    }
    struct Job: Codable, Hashable, Identifiable {
        var id: Int
        var name: String
        var state: String
        var started: Double?
        var ended: Double?
        var steps: [Step]
    }

    var state: String
    var jobs: [Job]
}

struct ProjectBuildAction: Encodable {
    var action: String
    var build: String?
    var workflow: String?
    var branch: String?
}

extension BridgeClient {
    func projects(fresh: Bool) async throws -> ProjectList {
        try await send(ProjectList.self, method: "GET", path: "/v1/projects\(fresh ? "?fresh=1" : "")", timeoutOverride: 60)
    }
    func projectFolder(_ path: String, add: Bool) async throws -> ProjectList {
        try await send(ProjectList.self, method: add ? "POST" : "DELETE", path: "/v1/projects/folders",
                       requestBody: try body(FolderRequest(path: path)), timeoutOverride: 60)
    }
    func project(_ id: String) async throws -> ProjectInfo {
        try await send(ProjectInfo.self, method: "GET", path: "/v1/projects/\(id)", timeoutOverride: 60)
    }
    func projectAct(_ id: String, _ action: ProjectAction) async throws -> ProjectInfo {
        try await send(ProjectInfo.self, method: "POST", path: "/v1/projects/\(id)", requestBody: try body(action),
                       timeoutOverride: 320)
    }
    func projectDiff(_ id: String, file: String) async throws -> ProjectText {
        try await send(ProjectText.self, method: "GET", path: "/v1/projects/\(id)/diff?file=\(Self.escape(file))", timeoutOverride: 40)
    }
    func projectCommit(_ id: String, _ commit: String) async throws -> ProjectText {
        try await send(ProjectText.self, method: "GET", path: "/v1/projects/\(id)/diff?commit=\(Self.escape(commit))", timeoutOverride: 40)
    }
    func projectBuilds(_ id: String) async throws -> ProjectBuilds {
        try await send(ProjectBuilds.self, method: "GET", path: "/v1/projects/\(id)/builds", timeoutOverride: 100)
    }
    func projectBuild(_ id: String, _ build: Int) async throws -> ProjectBuildDetail {
        try await send(ProjectBuildDetail.self, method: "GET", path: "/v1/projects/\(id)/builds/\(build)", timeoutOverride: 60)
    }
    func projectBuildLog(_ id: String, _ build: Int) async throws -> ProjectText {
        try await send(ProjectText.self, method: "GET", path: "/v1/projects/\(id)/builds/\(build)/log", timeoutOverride: 100)
    }
    func projectBuildAct(_ id: String, _ action: ProjectBuildAction) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/projects/\(id)/builds", requestBody: try body(action),
                       timeoutOverride: 60)
    }
}

/// The Git projects on the laptop.
@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var list: ProjectList?
    @Published private(set) var problem: String?
    /// The opened projects, with their changes and commits.
    @Published private(set) var open: [String: ProjectInfo] = [:]
    /// What is running in a project: "push".
    @Published private(set) var busy: [String: String] = [:]
    private let connection: ConnectionManager

    init(connectionManager: ConnectionManager) { connection = connectionManager }

    func load(fresh: Bool = false) async {
        do {
            list = try await connection.call { try await $0.projects(fresh: fresh) }
            problem = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            problem = "Nex Bridge on the laptop is older than 5.2. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { problem = error.localizedDescription }
        }
    }

    func folder(_ path: String, add: Bool) async throws {
        list = try await connection.call { try await $0.projectFolder(path, add: add) }
    }

    func load(_ id: String) async throws {
        keep(try await connection.call { try await $0.project(id) })
    }

    /// What it did, in words.
    func act(_ id: String, _ action: ProjectAction) async throws -> String {
        guard busy[id] == nil else { return "" }
        busy[id] = action.action
        defer { busy[id] = nil }
        do {
            let new = try await connection.call { try await $0.projectAct(id, action) }
            keep(new)
            return new.message ?? "Done"
        } catch {
            // Half of it may have happened.
            try? await load(id)
            throw error
        }
    }

    private func keep(_ info: ProjectInfo) {
        open[info.id] = info
        if let index = list?.projects.firstIndex(where: { $0.id == info.id }) {
            var short = info
            (short.files, short.commits, short.branches, short.aside) = (nil, nil, nil, nil)
            list?.projects[index] = short
        }
    }
}
