import Foundation

/// Phonon-2.5 (Fermion Research: Parakeet TDT 0.6B v3 quantized to 156 MB, 25 languages incl.
/// uk/en) on MLX, run by `stt/phonon_sidecar.py` in Closy's own Python venv.
///
/// Measured on M2 Pro against WhisperKit large-v3 turbo, same phrases (03.11.2026):
/// ~60–90 ms per 4–7 s phrase vs 0.9–1.8 s; Ukrainian FLEURS WER 7.9 % (model card).
/// It picks the language itself (no way to force one), so the language is read off the text.
final class PhononEngine: @unchecked Sendable {
    static let packageSpec = "fermion-research[mlx]==0.2.15"
    static let model = "phonon-2.5"
    static var venv: URL { AppPaths.support.appendingPathComponent("phonon-venv", isDirectory: true) }
    static var python: URL { venv.appendingPathComponent("bin/python") }
    static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: python.path)
            && FileManager.default.fileExists(atPath: venv.appendingPathComponent(".closy-installed").path)
    }

    private let q = DispatchQueue(label: "closy.phonon")
    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var pending: [Int: CheckedContinuation<String?, Never>] = [:]
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var ready = false
    private var nextID = 0
    private var lastLanguage: String?
    private var sentHotwords: [String] = []
    private var stderrTail = ""

    var isLoaded: Bool { q.sync { ready && process?.isRunning == true } }

    // MARK: - Install

    /// Creates the venv and installs the pinned package (~1.3 GB with PyTorch and MLX).
    /// With uv (bundled by `scripts/build.sh`) nothing has to be installed first: uv downloads its
    /// own Python 3.12 into Closy's folder. A system Python 3.10–3.13 is the fallback.
    static func install(progress: @escaping @Sendable (String) -> Void) async throws {
        try? FileManager.default.removeItem(at: venv)
        if let uv = ToolPaths.uv {
            var env = ProcessInfo.processInfo.environment
            env["UV_PYTHON_INSTALL_DIR"] = AppPaths.support.appendingPathComponent("python", isDirectory: true).path
            env["UV_CACHE_DIR"] = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Closy/uv", isDirectory: true).path
            env["UV_NO_CONFIG"] = "1" // the user's own uv.toml does not apply here
            progress(L("Phonon: готовлю Python 3.12"))
            try await run(uv, ["venv", "--managed-python", "--python", "3.12", venv.path], env: env, progress: progress)
            progress(L("Phonon: ставлю %@ (~1,3 ГБ, первый раз несколько минут)", packageSpec))
            // The versions measured on 04.11.2026 (stt/constraints.txt), not whatever is newest today.
            var args = ["pip", "install", "--python", venv.path, packageSpec]
            if let c = Bundle.main.resourceURL?.appendingPathComponent("stt/constraints.txt"),
               FileManager.default.fileExists(atPath: c.path) { args += ["--constraint", c.path] }
            try await run(uv, args, env: env, progress: progress)
        } else {
            guard let python = ToolPaths.python else {
                throw err(L("Нужен Python 3.10–3.13 (brew install python@3.12)"))
            }
            progress(L("Phonon: создаю окружение Python"))
            try await run(python, ["-m", "venv", venv.path], progress: progress)
            progress(L("Phonon: ставлю %@ (~1,3 ГБ, первый раз несколько минут)", packageSpec))
            try await run(Self.python.path, ["-m", "pip", "install", "--disable-pip-version-check", "-q", packageSpec], progress: progress)
        }
        try Data().write(to: venv.appendingPathComponent(".closy-installed"))
    }

    private static func run(_ exe: String, _ args: [String], env: [String: String]? = nil,
                            progress: @escaping @Sendable (String) -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            if let env { p.environment = env }
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            var tail = ""
            out.fileHandleForReading.readabilityHandler = { h in
                let s = String(decoding: h.availableData, as: UTF8.self)
                guard !s.isEmpty else { return }
                tail = String((tail + s).suffix(800))
                if let line = s.split(separator: "\n").last { progress("Phonon: " + line.prefix(120)) }
            }
            p.terminationHandler = { p in
                out.fileHandleForReading.readabilityHandler = nil
                if p.terminationStatus == 0 { c.resume() } else { c.resume(throwing: err("\(URL(fileURLWithPath: exe).lastPathComponent) \(args.first ?? ""): exit \(p.terminationStatus)\n\(tail)")) }
            }
            do { try p.run() } catch { c.resume(throwing: error) }
        }
    }

    // MARK: - Lifecycle

    func load(progress: @escaping @Sendable (Double?, String) -> Void) async throws {
        if isLoaded { return }
        if !Self.isInstalled {
            try await Self.install { progress(nil, $0) }
        }
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("stt/phonon_sidecar.py"),
              FileManager.default.fileExists(atPath: script.path) else {
            throw Self.err(L("Не найден stt/phonon_sidecar.py в бандле. Пересобери: scripts/build.sh"))
        }
        progress(nil, L("Phonon: загрузка модели (первый раз скачивает 156 МБ и компилирует шейдеры)"))
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            q.async {
                self.readyWaiter = c
                do { try self.spawn(script) } catch {
                    self.readyWaiter = nil
                    c.resume(throwing: error)
                }
            }
        }
    }

    func unload() {
        q.sync {
            try? stdin?.close()
            process?.terminate()
            process = nil
            stdin = nil
            ready = false
            sentHotwords = []
        }
    }

    private func spawn(_ script: URL) throws {
        let p = Process()
        p.executableURL = Self.python
        p.arguments = ["-I", script.path, Self.model]
        p.currentDirectoryURL = AppPaths.support
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.q.async { self.consume(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.q.async { self.stderrTail = String((self.stderrTail + String(decoding: d, as: UTF8.self)).suffix(1500)) }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.q.async { self.exited(proc.terminationStatus) }
        }
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
        buffer.removeAll()
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            switch obj["ev"] as? String {
            case "ready":
                ready = true
                readyWaiter?.resume()
                readyWaiter = nil
            case "result":
                if let id = obj["id"] as? Int, let c = pending.removeValue(forKey: id) { c.resume(returning: obj["text"] as? String ?? "") }
            case "error":
                let message = obj["message"] as? String ?? L("ошибка")
                if let id = obj["id"] as? Int, let c = pending.removeValue(forKey: id) {
                    c.resume(returning: nil)
                } else if let w = readyWaiter {
                    readyWaiter = nil
                    w.resume(throwing: Self.err(message))
                } else {
                    NSLog("Closy phonon: %@", message)
                }
            default: break
            }
        }
    }

    private func exited(_ code: Int32) {
        process = nil
        stdin = nil
        ready = false
        sentHotwords = []
        for c in pending.values { c.resume(returning: nil) }
        pending.removeAll()
        if let w = readyWaiter {
            readyWaiter = nil
            w.resume(throwing: Self.err(L("Phonon завершился с кодом %@.\n%@", "\(code)", String(stderrTail.suffix(600)))))
        }
    }

    private func write(_ obj: [String: Any]) {
        guard let stdin, var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        try? stdin.write(contentsOf: data)
    }

    // MARK: - Transcription

    func transcribe(_ samples: [Float], languages: String, hints: String, final: Bool) async -> (text: String, language: String?)? {
        guard samples.count > Int(kSampleRate * 0.3) else { return nil }
        let words = hints.components(separatedBy: ", ").filter { !$0.isEmpty }.prefix(25).map { $0 }
        var pcm = Data(count: samples.count * 2)
        pcm.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for (i, s) in samples.enumerated() { out[i] = Int16(max(-1, min(1, s)) * 32767).littleEndian }
        }
        let b64 = pcm.base64EncodedString()
        let text: String? = await withCheckedContinuation { c in
            q.async {
                guard self.ready else { c.resume(returning: nil); return }
                if words != self.sentHotwords {
                    self.sentHotwords = words
                    self.write(["op": "hotwords", "words": words])
                }
                self.nextID += 1
                self.pending[self.nextID] = c
                self.write(["op": "transcribe", "id": self.nextID, "pcm": b64])
            }
        }
        guard let text, !text.trimmed.isEmpty else { return nil }
        let allowed = languages.split(separator: "+").map(String.init).filter { $0 != "auto" }
        let language = q.sync { () -> String? in
            let l = Self.language(of: text, allowed: allowed, last: lastLanguage)
            if final, let l { lastLanguage = l }
            return l
        }
        return (text.trimmed, language)
    }

    /// Latin-dominant → en; Cyrillic → uk or ru by the letters only one of them has.
    /// With "uk+en", Russian-looking text still counts as uk (the answer goes out in Ukrainian).
    static func language(of text: String, allowed: [String], last: String?) -> String? {
        var cyrillic = 0, latin = 0, uk = 0, ru = 0
        for ch in text.lowercased().unicodeScalars {
            switch ch.value {
            case 0x0400...0x04FF:
                cyrillic += 1
                if "іїєґ".unicodeScalars.contains(ch) { uk += 1 }
                if "ыэъё".unicodeScalars.contains(ch) { ru += 1 }
            case 0x61...0x7A: latin += 1
            default: break
            }
        }
        var guess: String?
        if cyrillic == 0 && latin == 0 { guess = last }
        else if latin > cyrillic { guess = "en" }
        else if uk > ru { guess = "uk" }
        else if ru > uk { guess = "ru" }
        else { guess = (last == "uk" || last == "ru") ? last : nil }
        guard !allowed.isEmpty else { return guess ?? "uk" }
        if let g = guess, allowed.contains(g) { return g }
        let slavic: Set<String> = ["uk", "ru"]
        if guess == nil || slavic.contains(guess!) { return allowed.first { slavic.contains($0) } ?? allowed.first }
        return allowed.first
    }

    private static func err(_ s: String) -> NSError { NSError(domain: "Closy.Phonon", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
}
