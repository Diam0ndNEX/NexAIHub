import Foundation

// MARK: - App version

/// App version plumbing for M19: "version (build)" strings for the UI,
/// an app-vs-bridge compatibility check in plain words, and the
/// CHANGELOG.md parser behind Settings > What's new.
enum Versioning {
    /// Marketing version from the bundle (project.yml MARKETING_VERSION).
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            ?? "0.0.0"
    }

    /// Build number (CFBundleVersion). CI overrides it with the GitHub
    /// run number so two IPAs can always be told apart.
    static var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    /// "2.0.0 (47)" — what Settings and onboarding show.
    static var appVersionBuild: String {
        "\(appVersion) (\(buildNumber))"
    }

    /// Parses "major.minor.patch"; missing parts count as 0; an empty or
    /// non-numeric core is nil.
    static func parse(_ version: String) -> (major: Int, minor: Int, patch: Int)? {
        let core = version.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: " ").first ?? version
        guard !core.isEmpty else { return nil }
        let parts = core.split(separator: ".").prefix(3)
        var numbers: [Int] = []
        for part in parts {
            guard let value = Int(part) else { return nil }
            numbers.append(value)
        }
        while numbers.count < 3 { numbers.append(0) }
        return (numbers[0], numbers[1], numbers[2])
    }

    /// Compares major.minor only (the compatibility contract: the app and
    /// the bridge must agree on the milestone; patch levels may differ).
    static func comparesMilestone(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let a = parse(lhs), let b = parse(rhs) else { return nil }
        if a.major != b.major {
            return a.major < b.major ? .orderedAscending : .orderedDescending
        }
        if a.minor != b.minor {
            return a.minor < b.minor ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }

    /// nil when app and bridge fit together; otherwise one plain sentence
    /// saying WHICH side to update. The bridge is the laptop side: update
    /// it with git pull + ops/start-bridge.ps1.
    static func compatibilityMessage(appVersion: String,
                                     bridgeVersion: String?) -> String? {
        guard let bridgeVersion, !bridgeVersion.isEmpty else { return nil }
        switch comparesMilestone(appVersion, bridgeVersion) {
        case .orderedSame, nil:
            return nil
        case .orderedAscending:
            return "This app is \(appVersion) but the bridge is \(bridgeVersion) — the bridge is newer. Update the app: install a newer IPA."
        case .orderedDescending:
            return "The bridge is \(bridgeVersion) but this app is \(appVersion), so the bridge is older. Update the bridge: Settings > Laptop update, or git pull and Start Everything.bat."
        }
    }
}

// MARK: - CHANGELOG.md parsing

struct ChangelogEntry: Identifiable, Hashable {
    var id: String { version }
    var version: String
    var date: String
    var lines: [String]
}

/// Parses the repo CHANGELOG.md (newest version first). Sections look
/// like "## 2.0.0 - 2026-12-19" followed by "- ..." lines. The file is
/// bundled into the app as a resource, so the in-app changelog and the
/// repo file can never drift apart.
enum Changelog {
    static func parse(_ markdown: String) -> [ChangelogEntry] {
        var entries: [ChangelogEntry] = []
        var current: ChangelogEntry?
        var continues = false
        let headerPattern = "^##\\s+([^\\s-]+)\\s*-\\s*(.+)$"
        guard let headerRegex = try? NSRegularExpression(
            pattern: headerPattern, options: [.anchorsMatchLines]) else {
            return []
        }
        for line in markdown.components(separatedBy: .newlines) {
            let range = NSRange(line.startIndex..., in: line)
            if let match = headerRegex.firstMatch(in: line, range: range),
               let versionRange = Range(match.range(at: 1), in: line),
               let dateRange = Range(match.range(at: 2), in: line) {
                if let open = current { entries.append(open) }
                current = ChangelogEntry(version: String(line[versionRange]),
                                         date: String(line[dateRange])
                                            .trimmingCharacters(in: .whitespaces),
                                         lines: [])
                continue
            }
            guard current != nil else { continue }
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("- ") || text.hasPrefix("* ") {
                current?.lines.append(String(text.dropFirst(2)))
                continues = true
            } else if text.isEmpty {
                continues = false
            } else if continues, let last = current?.lines.indices.last {
                current?.lines[last] += " " + text   // a wrapped line
            } else {
                current?.lines.append(text)
                continues = true
            }
        }
        if let open = current { entries.append(open) }
        return entries
    }

    /// The bundled CHANGELOG.md text, or nil in odd build configurations.
    static var bundledText: String? {
        guard let url = Bundle.main.url(forResource: "CHANGELOG",
                                        withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return text
    }

    static func entries() -> [ChangelogEntry] {
        bundledText.map(parse) ?? []
    }

    /// Newest entry (CHANGELOG.md is newest-first).
    static var latest: ChangelogEntry? { entries().first }
}