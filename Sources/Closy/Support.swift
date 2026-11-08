import AppKit
import PDFKit

// MARK: - Paths

enum AppPaths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ensure(base.appendingPathComponent("Closy", isDirectory: true))
    }()
    static var profiles: URL { ensure(support.appendingPathComponent("profiles", isDirectory: true)) }
    static var models: URL { ensure(support.appendingPathComponent("models", isDirectory: true)) }
    static var agentCwd: URL { ensure(support.appendingPathComponent("agent-cwd", isDirectory: true)) }
    static var sessions: URL { ensure(support.appendingPathComponent("sessions", isDirectory: true)) }
    static var settingsFile: URL { support.appendingPathComponent("settings.json") }

    /// The bundled sidecar, or `CLOSY_AGENT` (dev override).
    static var agentScript: URL? {
        if let dev = ProcessInfo.processInfo.environment["CLOSY_AGENT"] { return URL(fileURLWithPath: dev) }
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("agent/agent.mjs"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    @discardableResult
    static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

// MARK: - External tools (GUI apps do not inherit the shell PATH)

enum ToolPaths {
    private static var cache: [String: String] = [:]

    /// The Node.js that `scripts/build.sh` puts into the app (official build, pinned), so Node does
    /// not have to be installed; a system one only for a bundle built without it.
    static var node: String? { bundled("node") ?? find("node", ["/opt/homebrew/bin/node", "/usr/local/bin/node", "~/.volta/bin/node"]) }
    /// uv sets up Python for Phonon (it downloads its own Python, so none has to be installed).
    static var uv: String? { bundled("uv") ?? find("uv", ["~/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]) }
    /// `claude` as the build found it in the user's shell (`ClosyClaude` in Info.plist: nvm and
    /// other version managers are not on a GUI app's PATH), else the usual install places.
    static var claude: String? {
        if let p = Bundle.main.object(forInfoDictionaryKey: "ClosyClaude") as? String, FileManager.default.isExecutableFile(atPath: p) { return p }
        return find("claude", ["~/.local/bin/claude", "~/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"])
    }

    private static func bundled(_ name: String) -> String? {
        let p = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)").path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }
    /// A Python MLX has wheels for (3.10–3.13), newest-tested first.
    static var python: String? {
        for v in ["3.12", "3.13", "3.11", "3.10"] {
            if let p = find("python\(v)", ["/opt/homebrew/bin/python\(v)", "/usr/local/bin/python\(v)", "/Library/Frameworks/Python.framework/Versions/\(v)/bin/python\(v)"]) { return p }
        }
        return nil
    }

    static func find(_ name: String, _ candidates: [String]) -> String? {
        if let hit = cache[name] { return hit }
        let fm = FileManager.default
        for c in candidates {
            let path = (c as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: path) { cache[name] = path; return path }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v \(name)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard let line = out.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces),
              fm.isExecutableFile(atPath: line) else { return nil }
        cache[name] = line
        return line
    }
}

// MARK: - Settings

struct AppSettings: Codable, Equatable {
    var fastModel = "haiku"
    var fastEffort = "low"
    var deepModel = "sonnet"
    var deepEffort = "low"

    var autoAnswer = true
    /// short | normal | long
    var answerLength = "normal"
    /// auto (language of the question) | uk | en
    var answerLanguage = "auto"
    /// auto | coding | design (see `InterviewMode`); sent with every turn, not in the system
    /// prompt, so switching it mid-call keeps the warm sessions.
    var interviewMode = "auto"
    /// Live coding in steps: see `Prompt.codingSteps`.
    var codeInSteps = true
    /// Cluely's "Smart": every answer, auto answers included, comes from the deep model.
    var smart = false
    /// "display" (the display under the mouse) | "window" (the front app's largest window)
    var captureArea = "display"
    /// Hotkeys only: the overlay lets every click through, like before the buttons existed.
    var clickThrough = false
    /// How windows are kept out of capture while Closy is hidden: see `Stealth.Mode` ("sharing" |
    /// "both" | "excludeShape"). Showing Closy in a share is the eye on the overlay, not a mode.
    var stealthMode = "sharing"
    /// Bumped when the recommended stealth mode changes: an older stored mode is reset to the new
    /// default once, a mode chosen after that is kept.
    var stealthRevision = 2

    /// Languages the interview can be in; the recognizer picks per phrase between them.
    /// "uk+en" | "uk" | "en" | "ru+en" | "auto"
    var sttLanguages = "uk+en"
    /// "phonon" (Phonon-2.5 on MLX, default) | "whisper" (WhisperKit on the Neural Engine)
    var sttEngine = "phonon"
    var sttModel = "large-v3-v20240930_626MB"
    var endpointMs = 700
    /// Unused since 04.11.2026 (fixed wait); kept so older settings files still decode.
    var mergeMs = 400
    /// Base pause before an auto answer; `Prompt.waitMs` shortens it after "?" and stretches it
    /// when the interviewer stopped mid-sentence.
    var pauseMs = 800
    var captureSystem = true
    var captureMic = false

    var glass = true
    var opacity = 0.9
    var fontSize = 13.0
    /// Bumped when the default font size changes: the old default stored in settings moves to the
    /// new one once, any other size the user picked is kept (14 → 13 on 05.11.2026, "too big").
    var fontRevision = 1
    var overlayWidth = 560.0
    var overlayHeight = 520.0
    var overlayOrigin: [Double]? = nil

    var activeProfileID: String? = nil
    /// Interface language: "uk" (default) | "ru" | "en". See `Loc`.
    var uiLanguage = "uk"

    static func load() -> AppSettings {
        var s = AppSettings()
        if let data = try? Data(contentsOf: AppPaths.settingsFile), let saved = try? JSONDecoder().decode(AppSettings.self, from: data) { s = saved }
        Loc.language = UILanguage(rawValue: s.uiLanguage) ?? .uk
        return s
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: AppPaths.settingsFile, options: .atomic) }
    }

    // Tolerate settings files written by older builds (missing keys get defaults).
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? def }
        fastModel = v(.fastModel, d.fastModel); fastEffort = v(.fastEffort, d.fastEffort)
        deepModel = v(.deepModel, d.deepModel); deepEffort = v(.deepEffort, d.deepEffort)
        autoAnswer = v(.autoAnswer, d.autoAnswer); answerLength = v(.answerLength, d.answerLength)
        answerLanguage = v(.answerLanguage, d.answerLanguage)
        interviewMode = d.interviewMode; codeInSteps = v(.codeInSteps, d.codeInSteps); smart = v(.smart, d.smart) // every launch starts in "Авто"
        captureArea = v(.captureArea, d.captureArea); clickThrough = v(.clickThrough, d.clickThrough)
        stealthMode = v(.stealthMode, d.stealthMode)
        stealthRevision = v(.stealthRevision, 0)
        // Revision 2 (04.11.2026): the exclude-shape layer ("shape", then "both") turned the overlay
        // into a grey rectangle on the user's own display during every screen share.
        // "off" was a mode until the eye on the overlay took over showing Closy in a share.
        if stealthRevision < d.stealthRevision || Stealth.Mode(rawValue: stealthMode) == nil || stealthMode == "off" {
            stealthMode = d.stealthMode
            stealthRevision = d.stealthRevision
        }
        sttLanguages = v(.sttLanguages, d.sttLanguages); sttModel = v(.sttModel, d.sttModel)
        sttEngine = v(.sttEngine, d.sttEngine)
        endpointMs = v(.endpointMs, d.endpointMs); mergeMs = v(.mergeMs, d.mergeMs); pauseMs = v(.pauseMs, d.pauseMs)
        captureSystem = v(.captureSystem, d.captureSystem); captureMic = v(.captureMic, d.captureMic)
        glass = v(.glass, d.glass); opacity = v(.opacity, d.opacity); fontSize = v(.fontSize, d.fontSize)
        fontRevision = v(.fontRevision, 0)
        if fontRevision < d.fontRevision {
            if fontSize == 14 { fontSize = d.fontSize }
            fontRevision = d.fontRevision
        }
        overlayWidth = v(.overlayWidth, d.overlayWidth); overlayHeight = v(.overlayHeight, d.overlayHeight)
        overlayOrigin = v(.overlayOrigin, d.overlayOrigin); activeProfileID = v(.activeProfileID, d.activeProfileID)
        uiLanguage = v(.uiLanguage, d.uiLanguage)
    }
}

// MARK: - Profiles
//
// One folder per target company: profile.json ({"name", "role"}) + resume.md, backstory.md,
// job.md, notes.md (see examples/profile in the repository).
// The files are the source of truth, so they can also be edited in any editor; the prompt is
// rebuilt from disk before every question.

struct Profile: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var role: String = ""
}

private struct ProfileMeta: Decodable {
    var name: String?
    var role: String?
}

enum ProfileField: String, CaseIterable, Identifiable {
    case resume, backstory, job, notes
    var id: String { rawValue }
    var file: String { rawValue + ".md" }
    var title: String {
        switch self {
        case .resume: return L("Резюме")
        case .backstory: return L("Легенда")
        case .job: return L("Вакансия")
        case .notes: return L("Заметки")
        }
    }
    var hint: String {
        switch self {
        case .resume: return L("Ровно то резюме, которое ушло в эту компанию. Это канон: даты, компании, стек и цифры не будут противоречить ему.")
        case .backstory: return L("Подробности за резюме: проекты, архитектура, цифры, конфликты и как решал, факапы, причины ухода, достижения. Чем больше конкретики, тем живее ответы.")
        case .job: return L("Текст вакансии и что известно о компании, продукте, стеке, команде. Используется, чтобы подогнать акценты и вопросы к интервьюеру.")
        case .notes: return L("Особые указания: зарплатные ожидания, сроки выхода, что не говорить, тон, на чём делать акцент.")
        }
    }
}

@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [Profile] = []

    init() { reload() }

    func folder(_ id: String) -> URL { AppPaths.ensure(AppPaths.profiles.appendingPathComponent(id, isDirectory: true)) }

    func reload() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: AppPaths.profiles, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var out: [Profile] = []
        for d in dirs where d.hasDirectoryPath {
            // The folder name is the id; profile.json only needs a name (a copied template may
            // have no id, or a stale one).
            let meta = d.appendingPathComponent("profile.json")
            if let data = try? Data(contentsOf: meta), let m = try? JSONDecoder().decode(ProfileMeta.self, from: data) {
                out.append(Profile(id: d.lastPathComponent, name: m.name ?? d.lastPathComponent, role: m.role ?? ""))
            } else {
                out.append(Profile(id: d.lastPathComponent, name: d.lastPathComponent))
            }
        }
        profiles = out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func profile(_ id: String?) -> Profile? { profiles.first { $0.id == id } }

    @discardableResult
    func create(name: String, copying source: String? = nil) -> Profile {
        let id = "p-" + String(UUID().uuidString.prefix(8)).lowercased()
        let p = Profile(id: id, name: name)
        saveMeta(p)
        for f in ProfileField.allCases {
            write(source.map { read($0, f) } ?? "", id, f)
        }
        reload()
        return p
    }

    func saveMeta(_ p: Profile) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(p) { try? data.write(to: folder(p.id).appendingPathComponent("profile.json"), options: .atomic) }
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p }
    }

    func delete(_ id: String) {
        try? FileManager.default.trashItem(at: folder(id), resultingItemURL: nil)
        reload()
    }

    func read(_ id: String, _ field: ProfileField) -> String {
        (try? String(contentsOf: folder(id).appendingPathComponent(field.file), encoding: .utf8)) ?? ""
    }

    func write(_ text: String, _ id: String, _ field: ProfileField) {
        try? text.write(to: folder(id).appendingPathComponent(field.file), atomically: true, encoding: .utf8)
    }
}

// MARK: - Importing resumes and notes

enum DocumentText {
    static let allowedExtensions = ["pdf", "docx", "doc", "rtf", "rtfd", "odt", "html", "htm", "txt", "md", "markdown"]

    static func extract(_ url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()
        let text: String
        switch ext {
        case "pdf":
            guard let doc = PDFDocument(url: url) else { throw err(L("Не удалось открыть PDF")) }
            text = (0..<doc.pageCount).compactMap { doc.page(at: $0)?.string }.joined(separator: "\n\n")
        case "docx", "doc", "rtf", "rtfd", "odt", "html", "htm":
            var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]
            switch ext {
            case "docx": options[.documentType] = NSAttributedString.DocumentType.officeOpenXML
            case "doc": options[.documentType] = NSAttributedString.DocumentType.docFormat
            case "odt": options[.documentType] = NSAttributedString.DocumentType.openDocument
            case "rtf": options[.documentType] = NSAttributedString.DocumentType.rtf
            case "rtfd": options[.documentType] = NSAttributedString.DocumentType.rtfd
            default: options[.documentType] = NSAttributedString.DocumentType.html
            }
            text = try NSAttributedString(url: url, options: options, documentAttributes: nil).string
        default:
            text = try String(contentsOf: url, encoding: .utf8)
        }
        let cleaned = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { throw err(L("В файле не найден текст (скан без текстового слоя?)")) }
        return cleaned
    }

    private static func err(_ s: String) -> NSError { NSError(domain: "Closy", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
}

// MARK: - Interview log (for review afterwards)

@MainActor
final class SessionLog {
    private var url: URL?

    func start() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        url = AppPaths.sessions.appendingPathComponent("\(f.string(from: Date())).md")
    }

    func append(_ text: String) {
        guard let url else { return }
        let data = Data((text + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var wordCount: Int { split(whereSeparator: { $0.isWhitespace }).count }
}

/// Quits and starts Closy again: macOS gives a running app a newly granted Screen Recording (or
/// System Audio) permission only after a restart. A detached `open` waits for this process to exit.
enum AppRelaunch {
    @MainActor static func now() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }
}
