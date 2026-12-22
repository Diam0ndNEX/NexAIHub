import Foundation

/// One thing the model did while answering: a file it made, or a tool it
/// used. The laptop sends it again, with the same id, when it changes.
struct ChatStep: Codable, Hashable, Identifiable {
    var id: String
    /// "file" or "tool"
    var kind: String
    /// running, waiting (for the owner), done, failed, refused, stopped
    var state: String
    var title: String
    var detail: String?
    var path: String?
    var size: Int?
    /// The script, exactly as it runs.
    var code: String?
    var output: String?
    /// The first script also sets up Python on the laptop.
    var firstTime: Bool?
    /// Where in the reply it happened, in UTF-8 bytes. Set by the app.
    var at: Int?

    var isFile: Bool { kind == "file" && path != nil }
    var isOpen: Bool { state == "running" || state == "waiting" }
}

extension ChatMessage {
    /// Adds or updates a step.
    mutating func apply(_ step: ChatStep) {
        var all = steps ?? []
        var step = step
        if let index = all.firstIndex(where: { $0.id == step.id }) {
            step.at = all[index].at
            all[index] = step
        } else {
            step.at = content.utf8.count
            all.append(step)
        }
        // A new version of a file replaces its older card.
        if step.isFile {
            all.removeAll { $0.id != step.id && $0.isFile && $0.path == step.path }
        }
        steps = all
    }

    /// The reply ended: nothing is running any more.
    mutating func closeSteps() {
        guard var all = steps else { return }
        for index in all.indices where all[index].isOpen { all[index].state = "stopped" }
        steps = all
    }
}

struct ChatToolsRequest: Encodable {
    var files = true
    /// The owner allowed every script of this chat.
    var alwaysRun = false
}

struct ScriptAnswer: Encodable {
    var step: String
    /// allow, always or deny
    var answer: String
}

struct ChatFile: Codable, Hashable, Identifiable {
    var path: String
    var size: Int
    var modified: Double

    var id: String { path }
}

struct ChatFilesResponse: Codable {
    var files: [ChatFile]
}

struct UploadedFile: Codable {
    var path: String
    var size: Int
    /// What the file says, for text and Office files.
    var text: String?
}

/// Folders on the laptop that are open for downloading.
struct LaptopFolders: Codable {
    struct Folder: Codable, Hashable, Identifiable {
        var id: Int
        var name: String
        var path: String
        var exists: Bool
    }

    var folders: [Folder]
    var suggestions: [String]
}

struct LaptopListing: Codable {
    struct Entry: Codable, Hashable, Identifiable {
        var name: String
        var folder: Bool
        var size: Int?
        var modified: Double

        var id: String { name }
    }

    var entries: [Entry]
    var more: Bool
}

struct FolderRequest: Encodable {
    var path: String
}

/// A prompt worth keeping.
struct SavedPrompt: Codable, Hashable, Identifiable {
    var id = UUID()
    var title: String
    var text: String
}

enum FileLook {
    static func icon(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "bmp", "tiff": "photo"
        case "mp3", "wav", "m4a", "flac", "ogg": "waveform"
        case "mp4", "mov", "mkv", "avi", "webm": "film"
        case "zip", "7z", "rar", "gz", "tar", "ipa", "apk": "doc.zipper"
        case "xlsx", "xls", "csv", "tsv": "tablecells"
        case "pptx", "ppt": "rectangle.on.rectangle"
        case "pdf": "doc.richtext"
        case "docx", "doc", "txt", "md", "rtf": "doc.text"
        case "html", "htm": "globe"
        case "swift", "py", "js", "ts", "json", "css", "ps1", "bat", "sh", "c", "cpp", "h",
             "cs", "java", "kt", "rs", "go", "xml", "yml", "yaml", "toml", "sql":
            "chevron.left.forwardslash.chevron.right"
        default: "doc"
        }
    }

    static func size(_ bytes: Int?) -> String {
        guard let bytes else { return "" }
        return Int64(bytes).formatted(.byteCount(style: .file))
    }

    /// The usual ending for a code block's language.
    static func ending(for language: String?) -> String {
        switch language?.lowercased() {
        case "python", "py": "py"
        case "javascript", "js": "js"
        case "typescript", "ts": "ts"
        case "powershell", "ps1", "ps": "ps1"
        case "batch", "bat", "cmd": "bat"
        case "bash", "sh", "shell", "zsh": "sh"
        case "markdown", "md": "md"
        case "csharp", "cs", "c#": "cs"
        case "c++", "cpp": "cpp"
        case "rust", "rs": "rs"
        case "kotlin", "kt": "kt"
        case "yaml", "yml": "yml"
        case let known? where ["html", "css", "json", "swift", "xml", "sql", "c", "java", "go",
                               "csv", "svg", "toml", "php", "rb", "lua"].contains(known): known
        default: "txt"
        }
    }
}

/// The name of a file the model wrote as a code block.
enum FileName {
    /// "```html countdown.html", "```html:countdown.html" or
    /// "```countdown.html" -> language and name.
    static func fence(_ info: String) -> (language: String?, name: String?) {
        let info = info.trimmingCharacters(in: .whitespaces)
        guard !info.isEmpty else { return (nil, nil) }
        if !info.contains(" "), !info.contains(":"), let name = clean(info) {
            return ((name as NSString).pathExtension.lowercased(), name)
        }
        let cut = info.firstIndex { $0 == " " || $0 == ":" } ?? info.endIndex
        let language = String(info[..<cut])
        guard cut < info.endIndex else { return (language, nil) }
        var rest = String(info[info.index(after: cut)...]).trimmingCharacters(in: .whitespaces)
        for key in ["title=", "filename=", "file=", "name="] where rest.lowercased().hasPrefix(key) {
            rest = String(rest.dropFirst(key.count))
        }
        return (language, clean(rest))
    }

    /// Many models put the name into a comment at the top.
    static func comment(in code: String) -> String? {
        for line in code.split(separator: "\n", maxSplits: 3).prefix(3) {
            var text = line.trimmingCharacters(in: .whitespaces)
            guard let mark = ["<!--", "//", "/*", "#", "::", "--", ";"].first(where: { text.hasPrefix($0) })
                    ?? (text.lowercased().hasPrefix("rem ") ? "rem " : nil) else { continue }
            text = text.dropFirst(mark.count).replacingOccurrences(of: "-->", with: "")
                .replacingOccurrences(of: "*/", with: "").trimmingCharacters(in: .whitespaces)
            if !text.contains(" "), let name = clean(text) { return name }
        }
        return nil
    }

    static func guess(fence: String?, code: String) -> String? {
        fence.flatMap { self.fence($0).name } ?? comment(in: code)
    }

    /// Only the last part of a path, and only when it looks like a file.
    private static func clean(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`{} "))
        let name = text.split { $0 == "/" || $0 == "\\" }.last.map(String.init) ?? ""
        guard name.count <= 80, name.range(of: #"^[\p{L}\p{N}_][\p{L}\p{N}_ .()\-]*\.[A-Za-z0-9]{1,8}$"#,
                                           options: .regularExpression) != nil else { return nil }
        return name
    }
}

/// Text as the bytes of a file, the way Windows expects it. The bridge does
/// the same (`file_bytes`).
enum FileFormat {
    static func data(_ text: String, name: String) -> Data {
        let ending = (name as NSString).pathExtension.lowercased()
        var text = text
        if ["bat", "cmd", "ps1", "psm1", "psd1", "reg", "vbs"].contains(ending) {
            // cmd stumbles over Unix line ends.
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
        }
        if ["ps1", "psm1", "psd1"].contains(ending) {
            // Without this mark Windows PowerShell reads umlauts wrong.
            return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        }
        return Data(text.utf8)
    }

    /// Writes it on this device, for the preview and for saving.
    static func write(_ text: String, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloads/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try data(text, name: name).write(to: file)
        return file
    }
}
