import Foundation

/// Runs `agent.mjs` (Claude Agent SDK) under the user's Node and speaks NDJSON with it. The user's
/// Claude key (see `ClaudeAuth`) goes into the sidecar's environment at every start.
@MainActor
final class AgentClient {
    enum Event {
        case ready
        case session(tier: String, model: String)
        case delta(id: String, text: String)
        case thinking(id: String, text: String)
        /// The deep tier is looking something up in the profile's folders.
        case lookup(id: String, tool: String, what: String)
        case done(id: String, ms: Int, ttft: Int, cancelled: Bool)
        case error(id: String?, message: String, kind: String?)
        case limits(UsageLimits)
        case restarted
    }

    var onEvent: ((Event) -> Void)?
    var onLog: ((String) -> Void)?
    /// The credential each start used.
    var onAuth: ((ClaudeAuth.Resolved) -> Void)?

    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var configuration: [String: Any]?
    private var restarts = 0
    private var stopping = false

    var isRunning: Bool { process?.isRunning == true }

    func start() throws {
        guard !isRunning else { return }
        guard let node = ToolPaths.node else { throw Self.err(L("Не найден Node.js. Пересобери Closy: ./install.sh")) }
        guard ToolPaths.claude != nil else {
            throw Self.err(L("Не найден Claude Code. Запусти ./install.sh ещё раз: он поставит Claude Code и откроет вход."))
        }
        guard let script = AppPaths.agentScript else { throw Self.err(L("Не найден agent.mjs в бандле. Пересобери Closy: ./install.sh")) }
        stopping = false

        let p = Process()
        p.executableURL = URL(fileURLWithPath: node)
        p.arguments = [script.path]
        p.currentDirectoryURL = AppPaths.agentCwd
        var env = ProcessInfo.processInfo.environment
        let dirs = [node, ToolPaths.claude ?? ""].filter { !$0.isEmpty }.map { ($0 as NSString).deletingLastPathComponent }
        env["PATH"] = (dirs + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
        env["NODE_NO_WARNINGS"] = "1"
        let auth = ClaudeAuth.resolve()
        ClaudeAuth.apply(auth, to: &env)
        onAuth?(auth)
        p.environment = env

        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self, weak p] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let p, self.process === p else { return } // the last words of a replaced process
                    self.consume(data)
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let s = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onLog?("agent stderr: " + s) } }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.exited(proc, code) } }
        }
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
        buffer.removeAll()
        if let configuration { write(configuration) }
    }

    func stop() {
        stopping = true
        try? stdin?.close()
        let p = process
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if p?.isRunning == true { p?.terminate() } }
        process = nil
        stdin = nil
    }

    /// A new process with a freshly read key; the sessions start over.
    func restart() {
        stop()
        do { try start(); onEvent?(.restarted) } catch { onEvent?(.error(id: nil, message: error.localizedDescription, kind: nil)) }
    }

    /// `files`: the plain-text mirror of the profile's folders when some of them are not in the
    /// prompt. The deep tier then gets Read/Grep/Glob over it (sidecar/agent.mjs checks every call);
    /// the fast tier never does: one lookup costs a model round trip or two, too slow for speech.
    func configure(system: String, settings: AppSettings, files: String? = nil) {
        let cfg: [String: Any] = [
            "op": "configure",
            "system": system,
            "tiers": [
                // No visible reasoning on either tier: summarized thinking delayed the first word by
                // ~1.7 s whenever the model reasoned (screenshot tasks, 04.11.2026). The sidecar and
                // the overlay still handle `thinking` events if a tier ever turns it on.
                // The fast tier (spoken answers) does not think at all: with adaptive thinking haiku
                // reasoned before behavioral stories, first word 2.2 s vs 0.9 s without, same
                // quality (04.11.2026). The deep tier keeps adaptive thinking for code and screens.
                "fast": ["model": settings.fastModel, "effort": settings.fastEffort, "thinking": false],
                "deep": ["model": settings.deepModel, "effort": settings.deepEffort, "lookup": true],
            ],
            "claudePath": ToolPaths.claude ?? "",
            "cwd": AppPaths.agentCwd.path,
            "files": files ?? "",
        ]
        if let old = configuration, NSDictionary(dictionary: old).isEqual(to: cfg) { return }
        configuration = cfg
        write(cfg)
    }

    /// Screenshots go first (oldest first), then the text that refers to them.
    func ask(id: String, tier: String, text: String, images: [Data] = []) {
        var content: [[String: Any]] = []
        for jpeg in images where !jpeg.isEmpty {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
        }
        content.append(["type": "text", "text": text])
        write(["op": "ask", "id": id, "tier": tier, "content": content])
    }

    func cancel(id: String) { write(["op": "cancel", "id": id]) }
    func reset() { write(["op": "reset"]) }

    private func write(_ obj: [String: Any]) {
        if !isRunning {
            do { try start() } catch { onEvent?(.error(id: obj["id"] as? String, message: error.localizedDescription, kind: nil)); return }
            if obj["op"] as? String == "configure" { return } // start() already sent it
        }
        guard let stdin, var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        do { try stdin.write(contentsOf: data) } catch { onLog?("agent write: \(error)") }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let ev = obj["ev"] as? String else { continue }
            switch ev {
            case "ready": restarts = 0; onEvent?(.ready)
            case "session": onEvent?(.session(tier: obj["tier"] as? String ?? "", model: obj["model"] as? String ?? ""))
            case "delta": onEvent?(.delta(id: obj["id"] as? String ?? "", text: obj["text"] as? String ?? ""))
            case "thinking": onEvent?(.thinking(id: obj["id"] as? String ?? "", text: obj["text"] as? String ?? ""))
            case "lookup":
                onEvent?(.lookup(id: obj["id"] as? String ?? "", tool: obj["tool"] as? String ?? "", what: obj["what"] as? String ?? ""))
            case "done":
                onEvent?(.done(id: obj["id"] as? String ?? "", ms: obj["ms"] as? Int ?? 0, ttft: obj["ttft"] as? Int ?? 0,
                               cancelled: obj["cancelled"] as? Bool ?? false))
            case "error":
                onEvent?(.error(id: obj["id"] as? String, message: obj["message"] as? String ?? L("ошибка"), kind: obj["kind"] as? String))
            case "limits":
                if let limits = Self.limits(obj) { onEvent?(.limits(limits)) }
            case "log": onLog?("agent: " + (obj["message"] as? String ?? ""))
            default: break
            }
        }
    }

    private func exited(_ proc: Process, _ code: Int32) {
        guard proc === process else { return } // an old process stopped by `restart()`
        process = nil
        stdin = nil
        guard !stopping else { return }
        onLog?("agent exited with \(code)")
        restarts += 1
        guard restarts <= 5 else {
            onEvent?(.error(id: nil, message: L("Агент Claude падает при запуске (код %@). Проверь `claude` в терминале.", "\(code)"), kind: nil))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(restarts)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopping else { return }
                do { try self.start(); self.onEvent?(.restarted) } catch { self.onEvent?(.error(id: nil, message: error.localizedDescription, kind: nil)) }
            }
        }
    }

    private static func limits(_ obj: [String: Any]) -> UsageLimits? {
        guard let raw = obj["windows"] as? [String: Any] else { return nil }
        var windows: [String: UsageLimits.Window] = [:]
        for (key, value) in raw {
            guard let w = value as? [String: Any], let used = (w["used"] as? NSNumber)?.doubleValue else { continue }
            let reset = (w["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            // A fraction (0.31) as measured; a percentage is tolerated in case the CLI changes.
            windows[key] = .init(key: key, used: used > 1 ? used / 100 : used, resetsAt: reset, status: w["status"] as? String)
        }
        guard !windows.isEmpty else { return nil }
        return UsageLimits(windows: windows, status: obj["status"] as? String, updated: Date())
    }

    private static func err(_ s: String) -> NSError { NSError(domain: "Closy.Agent", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
}
