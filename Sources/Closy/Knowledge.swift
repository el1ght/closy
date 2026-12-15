import AppKit
import PDFKit

// MARK: - Profile folders ("Папки")
//
// A profile can point at whole folders of the candidate's own material (notes, stories, project
// docs, interview prep): too much to paste into the four text fields. Closy reads the text out of
// them (Markdown, plain text, PDF, DOCX, HTML, code) into a plain-text mirror in Application Support
// (`knowledge/<profile id>/<folder>/…`, a converted file gets ".txt" appended) and never writes to
// the folders themselves.
// - The newest files, up to a size budget (Settings → Профиль → Папки), go into the system prompt
//   next to the backstory, so even the fast tier answers from them without a lookup.
//   Measured 30.11.2026, haiku (claude-haiku-5-5), the prompt cached: first token 0.67–0.69 s with
//   no files, 0.70–0.73 s with 150K chars (81K tokens), 0.74–0.87 s with 450K chars (230K tokens).
//   The first answer after a change re-caches the prompt: 1.6 / 2.0 / 3.5 s.
// - Files beyond the budget are listed by path, and the deep tier gets Read/Grep/Glob over the
//   mirror only (sidecar/agent.mjs guards every call). The fast tier gets no tools: one lookup is a
//   model round trip or two, too slow for a spoken answer.

/// Text out of a file of any supported kind. Safe off the main thread (HTML is stripped by hand:
/// the NSAttributedString HTML importer must run on the main thread).
enum KnowledgeText {
    /// Read as they are.
    static let plain: Set<String> = [
        "md", "markdown", "mdx", "txt", "text", "csv", "tsv", "json", "yaml", "yml", "toml", "ini", "xml", "org", "rst",
        "adoc", "tex", "swift", "kt", "kts", "java", "scala", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "rs",
        "rb", "php", "cs", "c", "h", "cc", "cpp", "hpp", "m", "mm", "dart", "sql", "graphql", "gql", "proto", "sh", "zsh",
        "bash", "vue", "svelte", "css", "scss", "gradle", "tf", "ex", "exs", "lua",
    ]
    /// Converted to text: PDF through PDFKit, HTML by stripping tags, the rest through NSAttributedString.
    static let converted: Set<String> = ["pdf", "html", "htm", "docx", "doc", "rtf", "odt"]
    /// What a file is, in the order files go into the prompt: notes written by hand first (the facts
    /// about the candidate are there), then exported or downloaded documents, then code and data.
    enum Kind: Int, Comparable, Sendable {
        case note, export, code
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }
    static func kind(ext: String) -> Kind {
        if ["pdf", "html", "htm"].contains(ext) { return .export }
        if ["md", "markdown", "mdx", "txt", "text", "org", "rst", "adoc", "tex", "docx", "doc", "rtf", "odt"].contains(ext) { return .note }
        return .code
    }

    /// Hashed word 3-grams. Two exports of one document (a PDF and the HTML it was printed from, the
    /// .txt of a cover letter) share nearly all of them, whatever the layout or hyphenation.
    static func shingles(_ text: String) -> Set<Int> {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        var out = Set<Int>()
        guard words.count >= 3 else { return out }
        out.reserveCapacity(words.count)
        for i in 0..<(words.count - 2) {
            var h = Hasher()
            h.combine(words[i]); h.combine(words[i + 1]); h.combine(words[i + 2])
            out.insert(h.finalize())
        }
        return out
    }
    static let maxPlainBytes = 4 << 20
    static let maxConvertedBytes = 60 << 20

    static func extract(_ url: URL, ext: String) throws -> String {
        let raw: String
        switch ext {
        case "pdf":
            guard let doc = PDFDocument(url: url) else { throw NSError(domain: "Closy.Knowledge", code: 1) }
            raw = (0..<doc.pageCount).compactMap { doc.page(at: $0)?.string }.joined(separator: "\n\n")
        case "html", "htm":
            raw = html(decode(try Data(contentsOf: url)) ?? "")
        case "docx", "doc", "rtf", "odt":
            let type: NSAttributedString.DocumentType = ext == "docx" ? .officeOpenXML : ext == "doc" ? .docFormat : ext == "odt" ? .openDocument : .rtf
            raw = try NSAttributedString(url: url, options: [.documentType: type], documentAttributes: nil).string
        default:
            raw = decode(try Data(contentsOf: url)) ?? ""
        }
        return clean(raw)
    }

    /// UTF-8, UTF-16 with a BOM, else Windows-1251 (old Russian and Ukrainian .txt). nil for binary data.
    static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        if data.prefix(8192).contains(0) { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251)
    }

    static func html(_ source: String) -> String {
        var s = source
        let rules: [(String, String)] = [
            ("(?is)<(script|style|noscript|svg|head|template)\\b.*?</\\1\\s*>", " "),
            ("(?s)<!--.*?-->", " "),
            ("(?i)<br\\s*/?>", "\n"),
            ("(?i)<li\\b[^>]*>", "\n- "),
            ("(?i)</(p|div|tr|h[1-6]|section|article|header|footer|blockquote|pre|table|ul|ol|dt|dd)\\s*>", "\n"),
            ("<[^>]*>", ""),
            ("[ \\t\\f\\v]+", " "),
            ("(?m)^ +| +$", ""),
        ]
        for (pattern, template) in rules {
            s = s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return entities(s)
    }

    private static let named: [String: String] = [
        "nbsp": " ", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "mdash": "—", "ndash": "–", "hellip": "…",
        "laquo": "«", "raquo": "»", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•", "middot": "·",
        "copy": "©", "rarr": "→", "larr": "←", "times": "×", "amp": "&",
    ]

    private static func entities(_ s: String) -> String {
        guard s.contains("&"), let re = try? NSRegularExpression(pattern: "&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z]{2,8});") else { return s }
        let ns = s as NSString
        var out = "", last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            var value: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                value = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                value = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                value = named[name.lowercased()]
            }
            guard let value else { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + value
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// The same clean-up as an imported resume, and a file can never close the `<file>` tag around it.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{0000}", with: "")
            .replacingOccurrences(of: "</file>", with: "</ file>")
            .replacingOccurrences(of: "\n[ \t]*\n([ \t]*\n)+", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct KnowledgeFile: Equatable, Sendable {
    /// Where the model sees it, relative to the mirror root: "cv/notes/story.md", "cv/CV 2025.pdf.txt".
    let path: String
    /// The original file.
    let source: String
    let modified: Date
    let chars: Int
    /// The profile's list entry it came from (a lower one goes into the prompt first).
    var entry = 0
    var kind = KnowledgeText.Kind.note
    var inPrompt = false
    /// Its text was mostly in the prompt already (the same document in another format, an older
    /// version): left out of the prompt and of the list of the other files, still in the mirror.
    var duplicate = false
}

/// One entry of the profile's list: a folder, or a single file.
struct KnowledgeFolder: Equatable, Sendable, Identifiable {
    let path: String
    /// Its directory (a file: its name) under the mirror root.
    var name = ""
    var found = true
    var isFile = false
    /// A file entry that an entry above already includes.
    var alreadyIncluded = false
    var files = 0, chars = 0, inPrompt = 0, duplicates = 0
    /// Skipped: no text in them (scans, empty files), other formats (images, spreadsheets),
    /// over the size limit, unreadable.
    var noText = 0, unsupported = 0, tooBig = 0, failed = 0
    /// Stopped at `KnowledgeScanner.maxFiles`.
    var capped = false
    var id: String { path }
}

struct KnowledgeSnapshot: Equatable, Sendable {
    struct Key: Equatable, Sendable {
        let profile: String
        let folders: [String]
        let budget: Int
    }
    let key: Key
    /// The plain-text mirror the deep tier may read.
    let root: URL
    var folders: [KnowledgeFolder]
    /// Newest first.
    var files: [KnowledgeFile]
    /// The `<file>` blocks of the files in the prompt, by path.
    var promptText: String
    var scannedAt: Date

    var inPrompt: [KnowledgeFile] { files.filter(\.inPrompt) }
    var inPromptChars: Int { inPrompt.reduce(0) { $0 + $1.chars } }
    /// The files that did not fit the budget, newest first: listed by path, looked up by the deep tier.
    var rest: [KnowledgeFile] { files.filter { !$0.inPrompt && !$0.duplicate } }
    var hasMore: Bool { files.contains { !$0.inPrompt && !$0.duplicate } }

    /// Whether the prompt built from both would be the same.
    func samePrompt(as other: KnowledgeSnapshot) -> Bool {
        func sig(_ f: KnowledgeFile) -> String { "\(f.path)|\(f.chars)|\(f.inPrompt)|\(f.duplicate)" }
        return key == other.key && root == other.root && promptText == other.promptText && files.map(sig) == other.files.map(sig)
    }

    static func root(for profileID: String) -> URL {
        AppPaths.knowledge.appendingPathComponent(profileID, isDirectory: true)
    }
}

/// Extracted text by source file, so a rescan only reads what changed. nil text: the file could
/// not be read (kept, so it is not retried every scan).
final class KnowledgeCache: @unchecked Sendable {
    struct Entry { let modified: Date; let size: Int; let text: String?; let chars: Int }
    private var entries: [String: Entry] = [:]
    private let lock = NSLock()

    func get(_ path: String, modified: Date, size: Int) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[path], e.modified == modified, e.size == size else { return nil }
        return e
    }

    func set(_ path: String, _ entry: Entry) {
        lock.lock(); defer { lock.unlock() }
        entries[path] = entry
    }
}

enum KnowledgeScanner {
    static let maxFiles = 5000
    /// Folders that hold tools' output, not the candidate's material.
    static let skipDirs: Set<String> = [
        "node_modules", "build", "dist", "out", "target", "DerivedData", "Pods", "vendor", "venv", "__pycache__",
    ]

    static func scan(_ key: KnowledgeSnapshot.Key, cache: KnowledgeCache) -> KnowledgeSnapshot {
        let fm = FileManager.default
        let root = KnowledgeSnapshot.root(for: key.profile)
        var folders: [KnowledgeFolder] = []
        var files: [KnowledgeFile] = []
        var texts: [String: String] = [:]
        var names = Set<String>()
        var seen = Set<String>()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey, .fileSizeKey]

        /// A unique name under the mirror root, like the entry's own.
        func uniqueName(_ stem: String, ext: String = "") -> String {
            var name = stem + ext, n = 2
            while names.contains(name.lowercased()) { name = "\(stem)-\(n)\(ext)"; n += 1 }
            names.insert(name.lowercased())
            return name
        }

        /// Reads one file into `files`/`texts`, or counts why it was skipped.
        func add(_ url: URL, values: URLResourceValues?, path makePath: (Bool) -> String, entry: Int, into folder: inout KnowledgeFolder) {
            let ext = url.pathExtension.lowercased()
            let plain = KnowledgeText.plain.contains(ext)
            guard plain || KnowledgeText.converted.contains(ext) else { folder.unsupported += 1; return }
            let size = values?.fileSize ?? 0
            guard size <= (plain ? KnowledgeText.maxPlainBytes : KnowledgeText.maxConvertedBytes) else { folder.tooBig += 1; return }
            guard files.count < maxFiles else { folder.capped = true; return }
            guard seen.insert(url.standardizedFileURL.path).inserted else { return } // in an entry above
            let modified = values?.contentModificationDate ?? .distantPast
            let path = makePath(plain)
            guard texts[path] == nil else { return } // "x.pdf.txt" next to "x.pdf": the same text twice

            var cached = cache.get(url.path, modified: modified, size: size)
            if cached == nil {
                // The mirror from an earlier run is the cache across launches: a mirror file
                // carries its source's modification date (see `syncMirror`).
                let mirrored = root.appendingPathComponent(path)
                let text: String?
                if let m = (try? fm.attributesOfItem(atPath: mirrored.path))?[.modificationDate] as? Date,
                   abs(m.timeIntervalSince(modified)) < 0.001, let t = try? String(contentsOf: mirrored, encoding: .utf8) {
                    text = t
                } else {
                    text = try? KnowledgeText.extract(url, ext: ext)
                }
                cached = .init(modified: modified, size: size, text: text, chars: text?.count ?? 0)
                cache.set(url.path, cached!)
            }
            guard let entryText = cached, let text = entryText.text else { folder.failed += 1; return }
            guard !text.isEmpty else { folder.noText += 1; return }
            files.append(KnowledgeFile(path: path, source: url.path, modified: modified, chars: entryText.chars,
                                       entry: entry, kind: KnowledgeText.kind(ext: ext)))
            texts[path] = text
            folder.files += 1
            folder.chars += entryText.chars
        }

        for (entry, itemPath) in key.folders.enumerated() {
            let base = URL(fileURLWithPath: itemPath).standardizedFileURL
            var folder = KnowledgeFolder(path: itemPath)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: base.path, isDirectory: &isDir) else {
                folder.found = false
                folders.append(folder)
                continue
            }
            if !isDir.boolValue {
                // A single file: straight under the mirror root, by its own name.
                folder.isFile = true
                let ext = KnowledgeText.plain.contains(base.pathExtension.lowercased()) ? "" : ".txt"
                if seen.contains(base.path) {
                    folder.alreadyIncluded = true
                } else {
                    let name = uniqueName(base.deletingPathExtension().lastPathComponent, ext: (base.pathExtension.isEmpty ? "" : "." + base.pathExtension) + ext)
                    folder.name = name
                    add(base, values: try? base.resourceValues(forKeys: Set(keys)), path: { _ in name }, entry: entry, into: &folder)
                }
                folders.append(folder)
                continue
            }
            let stem = base.lastPathComponent.isEmpty || base.lastPathComponent == "/" ? "folder" : base.lastPathComponent
            let name = uniqueName(stem)
            folder.name = name
            guard let walker = fm.enumerator(at: base, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
                folder.found = false
                folders.append(folder)
                continue
            }
            let depth = base.pathComponents.count
            for case let url as URL in walker {
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if skipDirs.contains(url.lastPathComponent) { walker.skipDescendants() }
                    continue
                }
                guard values?.isRegularFile == true else { continue }
                let rel = url.pathComponents.dropFirst(depth).joined(separator: "/")
                add(url, values: values, path: { plain in name + "/" + rel + (plain ? "" : ".txt") }, entry: entry, into: &folder)
                if folder.capped { break }
            }
            folders.append(folder)
        }

        // Into the prompt, as many as fit the budget: documents entry by entry (the list order is
        // the user's priority), in each notes before exports, the newest first; then code and data.
        // A file too big for what is left is skipped and smaller ones still go in. A file whose
        // text is 80 % in the prompt already is a copy (measured 30.11.2026 on a real folder: a
        // cover letter as .pdf, .txt and the .html it was printed from; tailored CV versions).
        files.sort { $0.modified != $1.modified ? $0.modified > $1.modified : $0.path < $1.path }
        let order = files.indices.sorted { a, b in
            let x = files[a], y = files[b]
            if (x.kind == .code) != (y.kind == .code) { return y.kind == .code }
            if x.entry != y.entry { return x.entry < y.entry }
            if x.kind != y.kind { return x.kind < y.kind }
            return a < b
        }
        var used = 0
        var known = Set<Int>()
        for i in order {
            let cost = files[i].chars + files[i].path.count + 32
            guard used + cost <= key.budget else { continue }
            let sh = KnowledgeText.shingles(texts[files[i].path] ?? "")
            let folder = folders.firstIndex { files[i].path == $0.name || files[i].path.hasPrefix($0.name + "/") }
            if sh.count >= 20, Double(sh.lazy.filter { known.contains($0) }.count) >= 0.8 * Double(sh.count) {
                files[i].duplicate = true
                if let folder { folders[folder].duplicates += 1 }
                continue
            }
            files[i].inPrompt = true
            used += cost
            known.formUnion(sh)
            if let folder { folders[folder].inPrompt += 1 }
        }
        let promptText = order.filter { files[$0].inPrompt }
            .map { "<file path=\"\(files[$0].path)\">\n\(texts[files[$0].path] ?? "")\n</file>" }
            .joined(separator: "\n")

        syncMirror(root: root, files: files, texts: texts)
        return KnowledgeSnapshot(key: key, root: root, folders: folders, files: files, promptText: promptText, scannedAt: Date())
    }

    /// Writes what changed (a mirror file carries its source's modification date), removes what is gone.
    static func syncMirror(root: URL, files: [KnowledgeFile], texts: [String: String]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        for f in files {
            let url = root.appendingPathComponent(f.path)
            if let m = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
               abs(m.timeIntervalSince(f.modified)) < 0.001 { continue }
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (texts[f.path] ?? "").write(to: url, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.modificationDate: f.modified], ofItemAtPath: url.path)
        }
        // Compared by the path relative to the root: standardized absolute URLs differ under a
        // symlink (an enumerated "/private/tmp/…" became "/tmp/…", a built one did not, and the
        // fresh mirror was deleted as stale; 30.11.2026).
        let keep = Set(files.map(\.path))
        var dirs: [String] = []
        if let walker = fm.enumerator(atPath: root.path) {
            for case let rel as String in walker {
                var isDir: ObjCBool = false
                let url = root.appendingPathComponent(rel)
                if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { dirs.append(rel); continue }
                if !keep.contains(rel) { try? fm.removeItem(at: url) }
            }
        }
        for dir in dirs.sorted(by: { $0.split(separator: "/").count > $1.split(separator: "/").count })
        where (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path))?.isEmpty == true {
            try? fm.removeItem(at: root.appendingPathComponent(dir))
        }
    }
}

/// The active profile's folders, scanned in the background. The prompt is built from the last
/// snapshot and never waits for a scan; when a scan changes what goes into the prompt, `onChange`
/// rebuilds it.
@MainActor
final class KnowledgeStore: ObservableObject {
    @Published private(set) var snapshot: KnowledgeSnapshot?
    @Published private(set) var scanning = false
    var onChange: (() -> Void)?

    private let cache = KnowledgeCache()
    private var running = false
    private var queued: KnowledgeSnapshot.Key?
    /// The prompt is rebuilt before every question; a rescan (stat only, unchanged files come from
    /// the cache) runs at most this often.
    private let staleAfter: TimeInterval = 15

    /// The snapshot to build the prompt from. Starts a rescan when there is none for these folders
    /// and budget yet, or it is older than `staleAfter`; until it ends, the profile's previous
    /// snapshot (another budget, a folder fewer) is used, so the prompt does not flap.
    func current(profile: Profile?, budget: Int) -> KnowledgeSnapshot? {
        guard let profile, !profile.folders.isEmpty else {
            if let s = snapshot, s.key.profile == profile?.id { // the last folder was removed
                snapshot = nil
                let root = s.root
                Task.detached { try? FileManager.default.removeItem(at: root) }
            }
            return nil
        }
        let key = KnowledgeSnapshot.Key(profile: profile.id, folders: profile.folders, budget: budget)
        if snapshot?.key != key || Date().timeIntervalSince(snapshot?.scannedAt ?? .distantPast) > staleAfter {
            rescan(key)
        }
        return snapshot?.key.profile == profile.id ? snapshot : nil
    }

    func rescan(_ key: KnowledgeSnapshot.Key) {
        guard !running else { queued = key; return }
        running = true
        scanning = true
        let cache = cache
        Task.detached(priority: .utility) { [weak self] in
            let result = KnowledgeScanner.scan(key, cache: cache)
            await self?.finished(result)
        }
    }

    private func finished(_ result: KnowledgeSnapshot) {
        running = false
        let changed = snapshot.map { !$0.samePrompt(as: result) } ?? true
        snapshot = result
        if let next = queued {
            queued = nil
            if next != result.key { rescan(next) }
        }
        scanning = running
        if changed { onChange?() }
    }
}
