import AppKit

/// How Closy reaches Claude.
///
/// Closy has no login of its own and never sees a Claude password or token. It runs the user's
/// installed `claude` (through the Agent SDK), and `claude` uses its own sign-in: `claude auth
/// login` in the browser, the flow Anthropic runs itself (Pro, Max, Team, Enterprise or a Console
/// account). Closy only shows that status (`ClaudeLogin`).
///
/// Optionally a Claude Console API key instead: `ANTHROPIC_API_KEY`, from the environment (Closy
/// started from a terminal) or a `.env` file, the one in the repository Closy was built from
/// (`scripts/build.sh` records that path in Info.plist as `ClosyRepo`), then `~/.config/closy/.env`.
/// Then exactly that key reaches the agent; the competing variables are removed.
enum ClaudeAuth {
    static let apiKeyKey = "ANTHROPIC_API_KEY"

    enum Kind: Equatable {
        /// Claude Code's own sign-in (see `ClaudeLogin`).
        case claudeLogin
        case apiKey
    }

    struct Resolved: Equatable {
        let kind: Kind
        /// Where the API key was found ("~/…/.env" or "переменная окружения"); nil for `claudeLogin`.
        let source: String?
        fileprivate let secret: String?

        var title: String {
            switch kind {
            case .claudeLogin: return L("Вход Claude Code")
            case .apiKey: return L("API-ключ Claude Console")
            }
        }

        /// "sk-ant-api03…a1b2": enough to tell keys apart, never the whole key.
        var masked: String? {
            guard let s = secret else { return nil }
            return s.count > 20 ? "\(s.prefix(13))…\(s.suffix(4))" : "…"
        }
    }

    /// The `.env` files Closy reads, first match wins.
    static var envFiles: [URL] {
        var out: [URL] = []
        if let repo = Bundle.main.object(forInfoDictionaryKey: "ClosyRepo") as? String, !repo.isEmpty {
            out.append(URL(fileURLWithPath: repo, isDirectory: true).appendingPathComponent(".env"))
        }
        out.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/closy/.env"))
        return out
    }

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Resolved {
        if let v = environment[apiKeyKey]?.trimmingCharacters(in: .whitespaces), !v.isEmpty {
            return Resolved(kind: .apiKey, source: L("переменная окружения %@", apiKeyKey), secret: v)
        }
        for url in envFiles {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if let v = parse(text)[apiKeyKey], !v.isEmpty { return Resolved(kind: .apiKey, source: display(url), secret: v) }
        }
        return Resolved(kind: .claudeLogin, source: nil, secret: nil)
    }

    /// With an API key: puts exactly it into the agent's environment. Without one the environment
    /// is left as it is, so `claude` uses its own sign-in (or a Bedrock / Vertex setup from the shell).
    static func apply(_ auth: Resolved, to env: inout [String: String]) {
        guard auth.kind == .apiKey, let secret = auth.secret else { return }
        for k in ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN"] { env[k] = nil }
        env[apiKeyKey] = secret
    }

    /// `KEY=value` lines; `#` comments, `export`, and single or double quotes are allowed.
    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let q = value.first, q == "\"" || q == "'", value.last == q {
                value = String(value.dropFirst().dropLast())
            } else if let hash = value.range(of: " #") {
                value = value[..<hash.lowerBound].trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty { out[key] = value }
        }
        return out
    }

    /// Opens the `.env` Closy reads in TextEdit, creating it (owner-only) from the template first.
    @MainActor
    static func openEnvFile() {
        let fm = FileManager.default
        let url = envFiles.first { fm.fileExists(atPath: $0.path) } ?? envFiles[0]
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let template = """
            # Closy: optional. Only for a Claude Console API key (pay as you go, platform.claude.com).
            # Without it Closy uses your Claude Code sign-in (claude auth login).
            # After editing, press «\(L("Проверить"))» in Closy settings.
            # \(apiKeyKey)=

            """
            fm.createFile(atPath: url.path, contents: Data(template.utf8), attributes: [.posixPermissions: 0o600])
        }
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Adds what to do when Claude rejected the sign-in. `kind` is the SDK's assistant error kind.
    static func explain(_ message: String, kind: String?, auth: Resolved) -> String {
        let m = message.lowercased()
        let rejected = kind == "authentication_failed" || kind == "oauth_org_not_allowed"
            || m.contains("failed to authenticate") || m.contains("not logged in") || m.contains("invalid api key")
            || m.contains("api error: 401") || m.contains("please run /login")
        guard rejected else { return message }
        let fix: String
        switch auth.kind {
        case .claudeLogin:
            fix = L("Claude Code не вошёл в аккаунт. Запусти ./install.sh ещё раз: он откроет вход в браузере. Потом «Проверить» в настройках.")
        case .apiKey:
            fix = L("API-ключ из %@ не принят. Проверь %@ в .env и нажми «Проверить» в настройках.", auth.source ?? ".env", apiKeyKey)
        }
        return message + "\n" + fix
    }

    private static func display(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}

/// Claude Code's own sign-in, from `claude auth status --json`. Measured 04.11.2026, Claude Code
/// 2.1.318: {"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"pro",…}. Closy only
/// reads it: installing Claude Code and signing in are done by ./install.sh.
struct ClaudeLogin: Equatable {
    var installed: Bool
    var loggedIn = false
    /// "claude.ai" (a subscription) or "console" (API billing), as Claude Code reports it.
    var method: String?
    /// "pro", "max", …
    var plan: String?

    var summary: String {
        guard installed else { return L("Claude Code не установлен") }
        guard loggedIn else { return L("Не выполнен вход") }
        if method == "claude.ai" { return L("Подписка Claude%@", plan.map { " " + $0.capitalized } ?? "") }
        return method.map { L("Вход: %@", $0) } ?? L("Вход выполнен")
    }

    /// Runs `claude auth status --json` off the main thread.
    static func check() async -> ClaudeLogin {
        guard let claude = ToolPaths.claude else { return ClaudeLogin(installed: false) }
        return await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: claude)
            p.arguments = ["auth", "status", "--json"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return ClaudeLogin(installed: true) }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ClaudeLogin(installed: true) }
            return ClaudeLogin(installed: true, loggedIn: obj["loggedIn"] as? Bool ?? false,
                               method: obj["authMethod"] as? String, plan: obj["subscriptionType"] as? String)
        }.value
    }

}

/// Plan usage, from the rate-limit headers that come back with Claude's answers (Agent SDK
/// `rate_limit_event`, see `sendLimits` in agent.mjs). Not available with an API key.
struct UsageLimits: Equatable {
    struct Window: Equatable {
        let key: String
        /// 0…1
        let used: Double
        let resetsAt: Date?
        let status: String?

        var percent: Int { Int((used * 100).rounded()) }
        /// For the overlay: "5ч", "7д".
        var short: String { key == "five_hour" ? L("5ч") : key.hasPrefix("seven_day") ? L("7д") : key }
        var title: String {
            switch key {
            case "five_hour": return L("5 часов")
            case "seven_day": return L("неделя")
            case "seven_day_opus": return L("неделя, Opus")
            case "seven_day_sonnet": return L("неделя, Sonnet")
            case "overage": return L("сверх лимита")
            default: return key
            }
        }
        /// "в 21:20", "завтра в 09:00", "7 нояб. в 09:00".
        var resetText: String? {
            guard let d = resetsAt else { return nil }
            let f = DateFormatter()
            f.locale = Loc.language.locale
            f.dateFormat = "HH:mm"
            let time = f.string(from: d)
            let cal = Calendar.current
            if cal.isDateInToday(d) { return L("в %@", time) }
            if cal.isDateInTomorrow(d) { return L("завтра в %@", time) }
            f.dateFormat = "d MMM"
            return L("%@ в %@", f.string(from: d), time)
        }
    }

    var windows: [String: Window]
    /// allowed | allowed_warning | rejected
    var status: String?
    var updated: Date

    /// The window closest to running out.
    var critical: Window? { windows.values.max { $0.used < $1.used } }
    var sorted: [Window] { windows.values.sorted { $0.key < $1.key } }
}
