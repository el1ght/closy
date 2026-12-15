import AppKit
import AVFoundation
import SwiftUI

enum Speaker { case them, me }

struct TranscriptLine: Identifiable {
    let id = UUID()
    let speaker: Speaker
    /// Interviewer lines grow while a question goes on after pauses (see `QuestionDraft`).
    var text: String
    let date: Date
    var language: String? = nil
}

struct Answer: Identifiable {
    enum State { case streaming, done, cancelled, failed }
    let id: String
    let mode: Prompt.Mode
    var question: String
    var tier: String
    /// Thumbnails of the screenshots sent with the request ("what Claude saw").
    var shots: [NSImage] = []
    var text = ""
    /// Summarized reasoning streamed before the answer (deep tier with a higher effort).
    var thinking = ""
    var state: State = .streaming
    var ttft = 0
    /// The sidecar id of the current attempt: a retry after a stall goes out under a new one, so
    /// late events of the stalled attempt are ignored.
    var wire = ""
    var retries = 0
    var sentAt = Date()
    /// The interviewer question (transcript line) this answers, if any.
    var questionLineID: UUID?
    /// When the interviewer's speech this answers ended, and when the first text came (timing
    /// lines in the session log).
    var speechEnd: Date?
    var firstText: Date?

    /// The text without a stray "—" in front of a real answer (the auto "no answer" marker).
    var displayText: String {
        if let f = text.first, "—–".contains(f), let s = text.dropFirst().first, s == "#" || s == ">" || s.isNewline {
            return String(text.dropFirst())
        }
        return text
    }

    /// The model's "— reason" reply: not a question, nothing to answer.
    var isSkip: Bool {
        let t = text.trimmed
        guard let f = t.first, "—–".contains(f) else { return false }
        return !t.contains("#") && !t.contains(">")
    }
    var skipReason: String { String(text.trimmed.dropFirst()).trimmed }

    /// First line "> question as understood" (auto and assist answers).
    var understood: String? {
        let t = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix(">") else { return nil }
        let line = String(t.prefix { $0 != "\n" }.dropFirst()).trimmed
        return line.isEmpty ? nil : line
    }
    /// The answer without the "> question" line.
    var body: String {
        let t = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix(">") else { return displayText }
        guard let nl = t.firstIndex(of: "\n") else { return "" }
        return String(t[t.index(after: nl)...]).trimmingCharacters(in: .newlines)
    }

    /// An auto answer that is (so far) only the "not a question" dash is never shown.
    var visible: Bool {
        guard mode == .auto else { return true }
        let t = text.trimmed
        return !t.isEmpty && !isSkip
    }
}

/// An auto answer the model declined ("— reason"), shown on the status line instead of silence.
struct SkippedQuestion {
    let question: String
    let reason: String
}

enum OverlayPane { case answers, transcript }

struct ScrollCommand: Equatable {
    var seq = 0
    var delta: CGFloat = 0
    var toTop = false
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var settings = AppSettings.load() {
        didSet { if settings != oldValue { if !replayMode { settings.save() }; settingsChanged(from: oldValue) } }
    }
    let profiles = ProfileStore()
    /// The active profile's folders, scanned in the background (see `KnowledgeStore`).
    let knowledge = KnowledgeStore()

    @Published private(set) var transcript: [TranscriptLine] = []
    @Published private(set) var liveThem = ""
    @Published private(set) var liveMe = ""
    @Published private(set) var answers: [Answer] = []
    @Published var selectedAnswerID: String?
    @Published private(set) var screenCleared = false

    @Published private(set) var listening = false
    @Published private(set) var sttReady = false
    @Published private(set) var sttProgress: Double?
    @Published private(set) var sttStatus = ""
    @Published private(set) var agentModel = ""
    /// The deep tier's resolved model (e.g. "sonnet-5-5"), shown when it wrote the current answer.
    @Published private(set) var deepModelName = ""
    @Published private(set) var agentReady = false
    @Published var lastError: String?
    @Published var interactive = false
    @Published var overlayVisible = true
    /// Whether Closy shows up in a screen share (the eye on the command bar). Every launch starts
    /// hidden, showing it takes a deliberate action (`shareEyeClicked`), and a share that starts
    /// while it is shown hides it again (`screenCaptureChanged`). Every change goes to the session log.
    @Published var visibleInShare = false {
        didSet {
            guard visibleInShare != oldValue else { return }
            applyStealth()
            diagnostic("share visibility: \(visibleInShare ? "VISIBLE" : "hidden")\(Stealth.captured ? " (a screen capture is running)" : "")")
        }
    }
    @Published private(set) var scrollCommand = ScrollCommand()
    /// Answers or the live transcript (Cluely's "Show transcript"), ⌥⌘Y.
    @Published var pane: OverlayPane = .answers
    /// Screenshots collected with ⌥⌘A; they go with the next request that is not an auto answer.
    @Published private(set) var queue: [ScreenShot] = []
    /// A short-lived line on the overlay: mode switched, screenshot queued, confirm reset.
    @Published private(set) var notice: String?
    /// Set by the app delegate: the gear on the command bar opens Settings.
    var openSettings: (() -> Void)?
    /// The interviewer's current question as it stands (re-recognized as one piece).
    @Published private(set) var questionText: String?
    /// When the pending auto answer goes out (nil: nothing pending).
    @Published private(set) var autoFireAt: Date?
    /// The last question the model declined, with its reason.
    @Published private(set) var lastSkip: SkippedQuestion?
    /// Plan usage from the rate-limit headers of the answers (the meter on the command bar).
    @Published private(set) var usage: UsageLimits?
    /// The Claude key the agent runs with (see `ClaudeAuth`).
    @Published private(set) var auth = ClaudeAuth.resolve()
    /// Claude Code's own sign-in (nil until checked).
    @Published private(set) var login: ClaudeLogin?

    let agent = AgentClient()
    private let transcriber = Transcriber()
    private let phonon = PhononEngine()
    /// The engine actually loaded ("phonon" | "whisper"); differs from Settings after a fallback.
    @Published private(set) var activeEngine = ""
    private let tap = SystemAudioTap()
    private let mic = MicCapture()
    private let themSegmenter = Segmenter()
    private let meSegmenter = Segmenter()
    private let log = SessionLog()

    private var sentIndex = 0
    private var autoTimer: Task<Void, Never>?
    private var partialBusy = false
    private var phraseGeneration: [Speaker: Int] = [.them: 0, .me: 0]
    private var sttHints = ""
    private var askSeq = 0
    private var requestSeq = 0
    private var pendingExplicit = 0
    private var interviewLanguage: String?
    /// Fingerprint of the last screenshot each tier received; auto answers attach a new one only
    /// when the screen changed since.
    private var lastSignature: [String: [UInt8]] = [:]
    private var resetArmedAt: Date?
    private var noticeTask: Task<Void, Never>?
    private var question: QuestionDraft?
    /// What each answer sent, to resend it when the first token does not come.
    private var payloads: [String: (tier: String, text: String, images: [Data])] = [:]
    /// How the last shown answer's "Say" began; the next request asks for a different start.
    private var lastOpener: String?

    /// The interviewer's current question: the phrases pauses split it into. They are re-recognized
    /// as one piece after each new phrase: on accented speech the pieces alone came out as
    /// "R8 limit." / "Форепа обликэпи.", the whole as "design a rate limiter for a public API"
    /// (Phonon, ~0.1 s for 10 s of audio, 04.11.2026).
    private struct QuestionDraft {
        let lineID: UUID
        var phrases: [[Float]]
        var texts: [String]
        var text: String
        var language: String?
        /// When the last phrase's speech ended (its final event minus the end-of-phrase pause).
        var lastSpeechEnd: Date
        var version = 0
        /// The version last sent as an auto answer (-1: none yet).
        var askedVersion = -1
        /// An answer to some version is on screen, or the model declined it as not a question.
        var answered = false
    }

    /// When the interviewer's current phrase started (for the silence between phrases).
    private var themPhraseStart: Date?

    // MARK: - Derived

    var activeProfile: Profile? { profiles.profile(settings.activeProfileID) ?? profiles.profiles.first }
    var visibleAnswers: [Answer] { answers.filter(\.visible) }
    var currentAnswer: Answer? {
        guard !screenCleared else { return nil }
        let v = visibleAnswers
        return v.first { $0.id == selectedAnswerID } ?? v.last
    }
    var currentPosition: (Int, Int)? {
        let v = visibleAnswers
        guard let a = currentAnswer, let i = v.firstIndex(where: { $0.id == a.id }) else { return nil }
        return (i + 1, v.count)
    }
    var thinking: Bool { answers.contains { $0.state == .streaming } }
    var interviewMode: Prompt.InterviewMode { Prompt.InterviewMode(stored: settings.interviewMode) }
    /// The call starts with the first recognized line, not with the app launch.
    var interviewStarted: Date? { transcript.first?.date }

    // MARK: - Boot

    /// `Closy --replay`: a recording is fed in instead of the audio taps, and nothing is logged.
    var replayMode = false
    var snapshotMode = false

    func boot() {
        if !replayMode { log.start() }
        if settings.activeProfileID == nil || profiles.profile(settings.activeProfileID) == nil {
            settings.activeProfileID = profiles.profiles.first?.id
        }
        agent.onEvent = { [weak self] in self?.handleAgent($0) }
        agent.onLog = { NSLog("Closy %@", $0) }
        agent.onAuth = { [weak self] in self?.auth = $0 }
        knowledge.onChange = { [weak self] in self?.refreshPrompt() }
        watchScreenCapture()
        for (seg, who) in [(themSegmenter, Speaker.them), (meSegmenter, Speaker.me)] {
            seg.endpointMs = settings.endpointMs
            seg.onEvent = { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.segmenterEvent(event, who) } }
            }
        }
        tap.onSamples = { [themSegmenter] in themSegmenter.feed($0) }
        tap.onError = { [weak self] msg in DispatchQueue.main.async { MainActor.assumeIsolated { self?.lastError = L("Системный звук: %@", msg) } } }
        tap.onNote = { [weak self] msg in DispatchQueue.main.async { MainActor.assumeIsolated { self?.diagnostic(msg) } } }
        mic.onSamples = { [meSegmenter] in meSegmenter.feed($0) }
        refreshPrompt()
        Task { await loadSTT() }
        Task { await refreshLogin() }
    }

    /// `Closy --snapshot` only: the fullest command bar (plan meter near its limit). The minutes
    /// counter needs a transcript, so the snapshot adds its width as a stand-in.
    func fillForSnapshot() {
        usage = UsageLimits(windows: ["seven_day": .init(key: "seven_day", used: 0.70, resetsAt: Date().addingTimeInterval(3600), status: "allowed")],
                            status: "allowed", updated: Date())
        // The 05.11.2026 screenshot: a long "not a question" reason widened the whole overlay.
        lastSkip = SkippedQuestion(question: "Сейчас буду смотреть, что там у нас по задаче",
                                   reason: "фраза без питання, незрозуміло до кого і про що, можливо, коментар про когось іншого")
    }

    func refreshLogin() async {
        login = await ClaudeLogin.check()
    }

    func shutdown() {
        closeQuestion()
        stopListening()
        phonon.unload()
        agent.stop()
    }

    // MARK: - Prompt

    /// Re-reads the profile from disk; the agent ignores an identical configuration.
    func refreshPrompt() {
        var fields: [ProfileField: String] = [:]
        if let p = activeProfile { for f in ProfileField.allCases { fields[f] = profiles.read(p.id, f) } }
        sttHints = Prompt.sttHints(fields)
        guard !snapshotMode else { return } // `--snapshot` renders views only: no agent, no Claude
        let files = knowledge.current(profile: activeProfile, budget: settings.knowledgeChars)
        agent.configure(system: Prompt.system(profile: activeProfile, fields: fields, settings: settings, knowledge: files),
                        settings: settings, files: files?.hasMore == true ? files?.root.path : nil)
    }

    /// After signing in to Claude Code or editing `.env`: re-checks the sign-in and starts a new
    /// agent process with it.
    func reloadCredentials() {
        usage = nil
        lastError = nil
        agent.restart()
        Task {
            await refreshLogin()
            flash(auth.kind == .apiKey ? L("Claude: %@", auth.title) : L("Claude: %@", login?.summary ?? auth.title))
        }
    }

    func newInterview() {
        for a in answers where a.state == .streaming { agent.cancel(id: a.wire) }
        autoTimer?.cancel()
        closeQuestion()
        autoFireAt = nil
        lastSkip = nil
        lastOpener = nil
        payloads.removeAll()
        agent.reset()
        transcript.removeAll()
        answers.removeAll()
        selectedAnswerID = nil
        sentIndex = 0
        interviewLanguage = nil
        lastSignature.removeAll()
        queue.removeAll()
        resetArmedAt = nil
        requestSeq += 1 // drop a request still waiting for its screenshot
        liveThem = ""
        liveMe = ""
        screenCleared = false
        log.start()
        refreshPrompt()
    }

    // MARK: - Speech

    private var sttLoadGeneration = 0

    /// Loads the engine chosen in Settings. If Phonon cannot start (not installed, no Python,
    /// crash), the session falls back to Whisper so a call is never left without recognition.
    func loadSTT() async {
        stopListening()
        sttLoadGeneration += 1
        let generation = sttLoadGeneration
        sttReady = false
        sttProgress = 0
        let report: @Sendable (Double?, String) -> Void = { p, s in
            Task { @MainActor in
                let st = AppState.shared
                guard st.sttLoadGeneration == generation else { return }
                if let p { st.sttProgress = p }
                st.sttStatus = s
            }
        }
        var engine = settings.sttEngine
        if engine == "phonon" {
            await transcriber.unload()
            do {
                try await phonon.load(progress: report)
            } catch {
                lastError = L("Phonon: %@\nПока работаю на Whisper.", error.localizedDescription)
                engine = "whisper"
            }
        }
        guard generation == sttLoadGeneration else { return }
        if engine == "whisper" {
            phonon.unload()
            do {
                try await transcriber.load(model: settings.sttModel) { p, s in report(p, s) }
            } catch {
                sttProgress = nil
                sttStatus = "Whisper: \(error.localizedDescription)"
                return
            }
        }
        guard generation == sttLoadGeneration else { return }
        activeEngine = engine
        // Phonon decodes a phrase in <0.1 s, so drafts can refresh often; Whisper shares the
        // Neural Engine with final decodes, so its drafts stay sparse.
        for seg in [themSegmenter, meSegmenter] {
            seg.partialEveryMs = engine == "phonon" ? 500 : 2000
            seg.minPartialSec = engine == "phonon" ? 0.6 : 1.5
        }
        sttReady = true
        sttProgress = nil
        sttStatus = ""
        if !replayMode { startListening() }
    }

    func reinstallPhonon() {
        Task {
            stopListening()
            phonon.unload()
            sttReady = false
            sttProgress = 0
            do {
                try await PhononEngine.install { s in Task { @MainActor in AppState.shared.sttStatus = s } }
            } catch {
                lastError = L("Установка Phonon: %@", error.localizedDescription)
            }
            await loadSTT()
        }
    }

    private func recognize(_ samples: [Float], _ langs: String, _ hints: String, final: Bool) async -> (text: String, language: String?)? {
        if activeEngine == "phonon" {
            return await phonon.transcribe(samples, languages: langs, hints: hints, final: final)
        }
        return await transcriber.transcribe(samples, languages: langs, hints: hints, final: final)
    }

    func toggleListening() { listening ? stopListening() : startListening() }

    /// Feeds a recording of the interviewer in real time, so the pauses, waits and the model run
    /// on the clock exactly as in a call (`Closy --replay`).
    func replay(_ samples: [Float]) async {
        let chunk = Int(kSampleRate * 0.02)
        let start = Date()
        var i = 0
        while i < samples.count {
            let end = min(i + chunk, samples.count)
            themSegmenter.feed(Array(samples[i..<end]))
            i = end
            let ahead = Double(i) / kSampleRate - Date().timeIntervalSince(start)
            if ahead > 0 { try? await Task.sleep(nanoseconds: UInt64(ahead * 1_000_000_000)) }
        }
    }

    func startListening() {
        guard sttReady else { sttStatus = L("модель распознавания ещё готовится"); return }
        var errors: [String] = []
        themSegmenter.endpointMs = settings.endpointMs
        meSegmenter.endpointMs = settings.endpointMs
        if settings.captureSystem {
            // Off the main thread: without the permission the tap waits 90 s for it (see `startAsync`).
            tapGeneration += 1
            let generation = tapGeneration
            tap.startAsync { error in
                DispatchQueue.main.async { MainActor.assumeIsolated { AppState.shared.tapStarted(error, generation) } }
            }
        }
        if settings.captureMic {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                do { try mic.start() } catch { errors.append(L("микрофон: %@", error.localizedDescription)) }
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    DispatchQueue.main.async { MainActor.assumeIsolated { if ok { AppState.shared.restartListening() } } }
                }
            default:
                errors.append(L("микрофон: нет доступа (Системные настройки → Конфиденциальность → Микрофон)"))
            }
        }
        listening = systemCapturing || mic.running
        lastError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    /// The system-audio tap runs (it starts asynchronously). A result from a start that a later
    /// stop or start superseded is ignored.
    private var systemCapturing = false
    private var tapGeneration = 0

    private func tapStarted(_ error: Error?, _ generation: Int) {
        guard generation == tapGeneration else { return }
        systemCapturing = error == nil
        if let error {
            lastError = [lastError, L("системный звук: %@", error.localizedDescription)].compactMap { $0 }.joined(separator: "\n")
        }
        listening = systemCapturing || mic.running
    }

    func stopListening() {
        tapGeneration += 1
        systemCapturing = false
        tap.stopAsync()
        mic.stop()
        themSegmenter.reset()
        meSegmenter.reset()
        liveThem = ""
        liveMe = ""
        listening = false
    }

    func restartListening() {
        guard listening || sttReady else { return }
        stopListening()
        startListening()
    }

    private func segmenterEvent(_ event: Segmenter.Event, _ who: Speaker) {
        switch event {
        case .speechStart:
            // The interviewer goes on: hold the pending auto answer until they pause again.
            if who == .them { autoTimer?.cancel(); autoFireAt = nil; themPhraseStart = Date() }
        case .discarded:
            // It was only a cough or a click: the held question still needs its answer.
            if who == .them { resumeAuto() }
        case .partial(let samples):
            guard !partialBusy else { return }
            partialBusy = true
            let gen = phraseGeneration[who] ?? 0
            let langs = settings.sttLanguages, hints = sttHints
            Task {
                let r = await recognize(samples, langs, hints, final: false)
                partialBusy = false
                guard let r, phraseGeneration[who] == gen else { return }
                if who == .them { liveThem = r.text } else { liveMe = r.text }
            }
        case .final(let samples):
            phraseGeneration[who, default: 0] += 1
            let langs = settings.sttLanguages, hints = sttHints
            // Timing is taken now, before recognition: the silence between phrases decides whether
            // this one continues the question.
            let ended = Date().addingTimeInterval(-Double(settings.endpointMs) / 1000)
            let started = themPhraseStart ?? ended.addingTimeInterval(-Double(samples.count) / kSampleRate)
            Task {
                let r = await recognize(samples, langs, hints, final: true)
                if who == .them { liveThem = "" } else { liveMe = "" }
                guard let r else {
                    if who == .them { resumeAuto() } // nothing recognized: do not drop the held question
                    return
                }
                if who == .them {
                    await addThemPhrase(samples, r.text, r.language, started: started, ended: ended)
                } else {
                    addMyLine(r.text, language: r.language)
                }
            }
        }
    }

    private func addMyLine(_ text: String, language: String?) {
        // The candidate answering ends the interviewer's question; a short "mm-hm" does not.
        if text.wordCount >= 3 { closeQuestion() }
        transcript.append(TranscriptLine(speaker: .me, text: text, date: Date(), language: language))
        log.append("- **\(L("Я"))**: \(text)")
    }

    /// A phrase of the interviewer: continues the current question when the silence before it was
    /// short (2.5 s once the question has an answer or was declined, 5 s while it has none),
    /// otherwise starts a new one. The whole question is then re-recognized as one piece and the
    /// auto answer is (re)scheduled.
    private func addThemPhrase(_ samples: [Float], _ text: String, _ language: String?, started: Date, ended: Date) async {
        if var q = question, q.phrases.count < 12,
           started.timeIntervalSince(q.lastSpeechEnd) <= (q.answered ? 2.5 : 5) {
            q.phrases.append(samples)
            q.texts.append(text)
            q.text = q.texts.joined(separator: " ")
            q.language = language ?? q.language
            q.lastSpeechEnd = ended
            q.version += 1
            question = q
        } else {
            closeQuestion()
            let line = TranscriptLine(speaker: .them, text: text, date: started, language: language)
            transcript.append(line)
            question = QuestionDraft(lineID: line.id, phrases: [samples], texts: [text], text: text, language: language, lastSpeechEnd: ended)
        }
        syncQuestionLine()

        if let q = question, q.phrases.count > 1, activeEngine == "phonon" {
            let joined = QuestionAudio.join(Array(q.phrases.suffix(10)))
            let r = await phonon.transcribe(joined, languages: settings.sttLanguages, hints: sttHints, final: true)
            // A newer phrase may have arrived meanwhile; it re-recognizes the question itself.
            if let r, var cur = question, cur.lineID == q.lineID, cur.version == q.version {
                cur.text = r.text
                cur.language = r.language ?? cur.language
                question = cur
                syncQuestionLine()
            }
        }
        if let l = question?.language { interviewLanguage = l }
        if settings.autoAnswer { scheduleAuto() }
    }

    private func syncQuestionLine() {
        guard let q = question else { questionText = nil; return }
        questionText = q.text
        if let i = transcript.lastIndex(where: { $0.id == q.lineID }) {
            transcript[i].text = q.text
            transcript[i].language = q.language
        }
    }

    /// The question is over: it goes to the session log as one line.
    private func closeQuestion() {
        if let q = question { log.append("- **\(L("Интервьюер"))**: \(q.text)") }
        question = nil
        questionText = nil
    }

    private func resumeAuto() {
        guard settings.autoAnswer, autoTimer == nil || autoTimer?.isCancelled == true,
              let q = question, q.version != q.askedVersion else { return }
        scheduleAuto()
    }

    /// Waits for the interviewer to go on, for as long as the end of the question suggests.
    private func scheduleAuto() {
        autoTimer?.cancel()
        guard let q = question else { autoFireAt = nil; return }
        let ms = Prompt.waitMs(after: q.text, base: settings.pauseMs)
        autoFireAt = Date().addingTimeInterval(Double(ms) / 1000)
        autoTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            guard !Task.isCancelled else { return }
            self?.autoFireAt = nil
            self?.fireAuto()
        }
    }

    private func fireAuto() {
        guard var q = question, q.version != q.askedVersion else { return }
        // "ok", "mm-hm", "добре": no request at all; they stay in the transcript.
        guard q.text.wordCount >= 3 || q.text.contains("?") else { return }
        let continued = q.askedVersion >= 0
        q.askedVersion = q.version
        question = q
        request(.auto, tier: tier, capture: screenWanted(.auto), question: q.text, continued: continued)
    }

    // MARK: - Asking

    /// The model tier for a request: "Умный" (Cluely's Smart) sends everything to the deep one.
    private var tier: String { settings.smart ? "deep" : "fast" }

    /// ⌥⌘↩: what to say now. `smart` (⌥⌘⇧↩) sends this one request to the deep model even when
    /// the "Умный" toggle is off.
    func answerNow(smart: Bool = false) {
        autoTimer?.cancel()
        autoFireAt = nil
        if var q = question { q.askedVersion = q.version; question = q }
        request(.assist, tier: smart ? "deep" : tier, capture: screenWanted(.assist), question: question?.text)
    }

    /// ⌥⌘2 / "Факт-чек": who got what wrong in the recent lines and how to put it right.
    func factCheck() {
        autoTimer?.cancel()
        request(.factcheck, tier: tier, capture: screenWanted(.factcheck))
    }

    func askManual(_ input: String) {
        var text = input.trimmed
        guard !text.isEmpty else { return }
        var tier = self.tier
        if text.hasPrefix("!") { tier = "deep"; text = String(text.dropFirst()).trimmed } // "!вопрос" → deep model
        request(.manual, tier: tier, instruction: text, capture: screenWanted(.manual))
    }

    /// ⌥⌘A: add a screenshot to the queue without asking (a task longer than one screen,
    /// the task plus the editor, an error after running the code).
    func queueScreenshot() {
        let area = settings.captureArea
        Task {
            do {
                let shot = try await ScreenGrab.capture(area: area)
                clearScreenshotError()
                if queue.count >= 5 { queue.removeFirst() }
                queue.append(shot)
                flash(L("📷 %@ в очереди: уйдут со следующей подсказкой (⌥⌘↩ или вопрос текстом)", "\(queue.count)"))
            } catch {
                lastError = L("Скриншот: %@", error.localizedDescription)
            }
        }
    }

    func clearQueue() { queue.removeAll() }

    func cycleMode() {
        let all = Prompt.InterviewMode.allCases
        let next = all[((all.firstIndex(of: interviewMode) ?? 0) + 1) % all.count]
        setMode(next)
    }

    /// "Экран": the screen goes with every request, answered by the deep model. "Авто": no
    /// screenshots, the fast model (unless "Умный"). The notice names the model that answers next:
    /// the header names the model of the answer on screen, which may still be one from the other
    /// mode (a user read that as "Авто stays on sonnet", 05.11.2026).
    func setMode(_ mode: Prompt.InterviewMode) {
        settings.interviewMode = mode.rawValue
        let deep = deepModelName.isEmpty ? settings.deepModel : deepModelName
        let fast = agentModel.isEmpty ? settings.fastModel : agentModel
        flash(mode.usesScreen
              ? L("режим «Экран»: скриншот с каждой подсказкой, отвечает %@", deep)
              : L("режим «Авто»: без экрана, отвечает %@", settings.smart ? deep : fast))
    }

    func togglePane() { pane = pane == .answers ? .transcript : .answers }

    /// ⌥⌘R twice within 3 s: a new interview (Cluely's "clear session context"). One press
    /// only arms it, so a stray keystroke does not wipe a running interview.
    func requestNewInterview() {
        if let t = resetArmedAt, Date().timeIntervalSince(t) < 3 {
            resetArmedAt = nil
            newInterview()
            flash(L("новое собеседование: контекст очищен"))
        } else {
            resetArmedAt = Date()
            flash(L("⌥⌘R ещё раз: новое собеседование (контекст будет очищен)"))
        }
    }

    private func flash(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// Whether a request takes a fresh screenshot: in the "Экран" mode, every one.
    /// (Separate "solve the screen" and "Экран" toggle once sent the screen without the question,
    /// or the question without the screen, 05.11.2026.)
    func screenWanted(_ mode: Prompt.Mode) -> Bool {
        interviewMode.usesScreen
    }

    /// Takes the screenshot (if wanted) off the main thread, then sends. Anything with a screenshot
    /// goes to the deep model: on the same coding screenshots (04.11.2026) sonnet/low started
    /// answering in 0.66–0.87 s every time, while haiku stopped to reason first (low: 0.6–3.3 s,
    /// high: 2.5–5.6 s). Speech-only requests stay on the fast model. A request overtaken by
    /// a newer one while its screenshot was being taken is dropped, so answers never arrive out
    /// of order. An auto answer never overtakes a request the candidate made: it is skipped while
    /// one is waiting for its screenshot (that request carries the same transcript lines).
    private func request(_ mode: Prompt.Mode, tier: String, instruction: String? = nil, capture: Bool,
                         question: String? = nil, continued: Bool = false) {
        let explicit = mode != .auto
        if !explicit && pendingExplicit > 0 { return }
        requestSeq += 1
        let seq = requestSeq
        guard capture else {
            let shots = explicit ? takeQueue() : []
            ask(mode, tier: shots.isEmpty ? tier : "deep", instruction: instruction, shots: shots, question: question, continued: continued)
            return
        }
        if explicit { pendingExplicit += 1 }
        let area = settings.captureArea
        Task {
            var shot: ScreenShot?
            var failure: String?
            do { shot = try await ScreenGrab.capture(area: area); clearScreenshotError() } catch { failure = error.localizedDescription }
            if explicit { pendingExplicit -= 1 }
            guard seq == requestSeq else { return }
            var shots = mode == .auto ? [] : takeQueue()
            if let shot, mode != .auto || ScreenGrab.changed(shot.signature, since: lastSignature["deep"]) {
                shots.append(shot)
            }
            if let failure {
                if mode == .auto { NSLog("Closy: screenshot for an auto answer failed: %@", failure) } else { lastError = L("Скриншот: %@", failure) }
            }
            // In the "Экран" mode even a request without a new screenshot (the screen did not
            // change) goes to the deep session: it has the earlier screenshots, the fast one does not.
            ask(mode, tier: shots.isEmpty && !interviewMode.usesScreen ? tier : "deep", instruction: instruction, shots: shots,
                question: question, continued: continued)
        }
    }

    private func clearScreenshotError() {
        if lastError?.hasPrefix(L("Скриншот:")) == true { lastError = nil }
    }

    private func takeQueue() -> [ScreenShot] {
        let q = queue
        queue.removeAll()
        return q
    }

    private func ask(_ mode: Prompt.Mode, tier: String, instruction: String? = nil, shots: [ScreenShot] = [],
                     question: String? = nil, continued: Bool = false) {
        refreshPrompt()
        for i in answers.indices where answers[i].state == .streaming {
            agent.cancel(id: answers[i].wire)
            answers[i].state = .cancelled
            payloads[answers[i].id] = nil
        }
        lastSkip = nil
        answers.removeAll { $0.state == .cancelled && !$0.visible }

        // Only what the session has not seen yet.
        let lines = Array(transcript[min(sentIndex, transcript.count)...])
        sentIndex = transcript.count
        let live = mode == .auto || liveThem.isEmpty ? nil : liveThem
        // Answer in the language the interviewer is speaking (Whisper's per-phrase detection),
        // unless Settings fix it. Typed requests keep the interview language too.
        let fixed = settings.answerLanguage(for: activeProfile) // the profile's choice (Settings → Profile)
        let language = fixed == "auto"
            ? (lines.last(where: { $0.speaker == .them })?.language ?? interviewLanguage)
            : fixed
        let text = Prompt.turn(mode: mode, interview: interviewMode, transcript: lines, live: live, instruction: instruction,
                               language: language, screenshots: shots.count, question: question, continued: continued,
                               previousOpener: lastOpener)
        if let last = shots.last { lastSignature[tier] = last.signature }

        askSeq += 1
        let id = "q\(askSeq)"
        let label: String
        switch mode {
        case .manual: label = instruction ?? ""
        case .factcheck: label = L("Факт-чек")
        default: label = question ?? live ?? transcript.last(where: { $0.speaker == .them })?.text ?? ""
        }
        var answer = Answer(id: id, mode: mode, question: label, tier: tier, shots: shots.map(\.thumb))
        answer.wire = id
        if mode == .auto || mode == .assist {
            answer.questionLineID = self.question?.lineID
            answer.speechEnd = self.question?.lastSpeechEnd
        }
        answers.append(answer)
        if answers.count > 200 { answers.removeFirst(answers.count - 200) }
        if mode != .auto { select(id) }
        let images = shots.map(\.jpeg)
        payloads[id] = (tier, text, images)
        agent.ask(id: id, tier: tier, text: text, images: images)
        armWatchdog(id)
    }

    /// No first token in time: resend once (a stuck session is interrupted, and closed if it does
    /// not respond, so the retry gets a working one); after that the answer fails visibly.
    private func armWatchdog(_ id: String) {
        guard let a = answers.first(where: { $0.id == id }) else { return }
        let limit: Double = a.tier == "deep" ? 12 : 7
        let wire = a.wire
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            self?.checkStalled(id, wire: wire, limit: limit)
        }
    }

    private func checkStalled(_ id: String, wire: String, limit: Double) {
        guard let i = answers.firstIndex(where: { $0.id == id }), answers[i].wire == wire, answers[i].state == .streaming,
              answers[i].text.isEmpty, answers[i].thinking.isEmpty, let p = payloads[id] else { return }
        agent.cancel(id: wire)
        if answers[i].retries == 0 {
            answers[i].retries = 1
            answers[i].wire = id + "-r"
            answers[i].sentAt = Date()
            agent.ask(id: answers[i].wire, tier: p.tier, text: p.text, images: p.images)
            armWatchdog(id)
        } else {
            payloads[id] = nil
            answers[i].state = .failed
            answers[i].text = L("⚠ Claude не начал отвечать ни за %@ с, ни после повтора. Проверь сеть и `claude` в терминале; ⌥⌘↩ спросить ещё раз.", "\(Int(limit))")
            select(id)
        }
    }

    private func markAnswered(_ lineID: UUID?) {
        guard let lineID, var q = question, q.lineID == lineID, !q.answered else { return }
        q.answered = true
        question = q
    }

    private func handleAgent(_ event: AgentClient.Event) {
        switch event {
        case .ready:
            agentReady = true
        case .session(let tier, let model):
            agentReady = true
            // A new session has seen no screenshot yet: the next request in "Экран" mode attaches one.
            lastSignature[tier] = nil
            let name = model.replacingOccurrences(of: "claude-", with: "")
            if tier == "fast" { agentModel = name } else { deepModelName = name }
        case .delta(let wire, let text):
            guard let i = answers.firstIndex(where: { $0.wire == wire }) else { return }
            let wasVisible = answers[i].visible
            if answers[i].firstText == nil { answers[i].firstText = Date() }
            answers[i].text += text
            if !wasVisible && answers[i].visible { // an auto answer turned out to be a real one
                select(answers[i].id)
                markAnswered(answers[i].questionLineID)
            }
        case .thinking(let wire, let text):
            guard let i = answers.firstIndex(where: { $0.wire == wire }) else { return }
            answers[i].thinking += text
        case .lookup(let wire, let tool, let what):
            // Shown as the last line under "Думаю (умный)…", and it counts as a sign of life for
            // the first-token watchdog: a lookup takes seconds before the first word.
            guard let i = answers.firstIndex(where: { $0.wire == wire }) else { return }
            let line = tool == "Read" ? L("читаю %@", what) : L("ищу в файлах: %@", what)
            answers[i].thinking += (answers[i].thinking.isEmpty ? "" : "\n") + line
            NSLog("Closy lookup %@ %@: %@", wire, tool, what)
        case .done(let wire, _, let ttft, let cancelled):
            guard let i = answers.firstIndex(where: { $0.wire == wire }) else { return }
            payloads[answers[i].id] = nil
            answers[i].ttft = ttft
            answers[i].state = cancelled ? .cancelled : .done
            logTiming(answers[i], cancelled ? "cancelled" : answers[i].isSkip ? "skipped" : answers[i].visible ? "answer" : "empty")
            if !answers[i].visible {
                // Declined as "not a question": say so on the status line instead of staying silent.
                if answers[i].isSkip && !cancelled {
                    lastSkip = SkippedQuestion(question: answers[i].question, reason: answers[i].skipReason)
                    markAnswered(answers[i].questionLineID)
                }
                answers.remove(at: i)
            } else if !cancelled {
                let a = answers[i]
                if let o = Prompt.opener(of: a.body) { lastOpener = o }
                log.append("\n> **\(a.understood ?? a.question)**\n\n\(a.body)\n")
            }
        case .limits(let limits):
            updateUsage(limits)
        case .error(let wire, let raw, let kind):
            let message = describeAgentError(raw, kind: kind)
            if let wire, let i = answers.firstIndex(where: { $0.wire == wire }) {
                payloads[answers[i].id] = nil
                let id = answers[i].id
                logTiming(answers[i], "error: \(message)")
                answers[i].state = .failed
                answers[i].text += (answers[i].text.isEmpty ? "" : "\n\n") + "⚠ \(message)"
                if answers[i].mode == .auto { select(id) }
            } else if wire == nil {
                lastError = message
            } else {
                // A request no longer on screen (replaced by a retry, cleared by a new interview).
                NSLog("Closy: error for a request no longer shown (%@): %@", wire ?? "", raw)
            }
        case .restarted:
            // The sidecar lost its history: resend the recent transcript with the next question.
            sentIndex = max(0, transcript.count - 40)
            lastSignature.removeAll()
            agentReady = false
        }
    }

    /// Merges a usage update (each session reports its own) and warns once when a window
    /// crosses 80%, so the limit does not run out in the middle of an interview.
    private func updateUsage(_ new: UsageLimits) {
        let before = usage?.critical?.used ?? 0
        var merged = usage ?? new
        merged.windows.merge(new.windows) { $1 }
        merged.status = new.status
        merged.updated = new.updated
        usage = merged
        if let c = merged.critical, c.used >= 0.8, before < 0.8 {
            flash(L("лимит Claude, %@: %@%%", c.title, "\(c.percent)") + (c.resetText.map { L(", сброс %@", $0) } ?? ""))
        }
    }

    private func describeAgentError(_ message: String, kind: String?) -> String {
        switch kind {
        case "idle_timeout": return L("Claude не отвечал %@ с, сессия перезапущена. ⌥⌘↩ спросить ещё раз.", "90")
        case "session_ended": return L("Сессия Claude завершилась, следующий вопрос начнёт новую.")
        case "closed": return L("Запрос остановлен.")
        default: break
        }
        let explained = ClaudeAuth.explain(message, kind: kind, auth: auth)
        guard explained == message else { Task { await refreshLogin() }; return explained }
        if kind == "rate_limit" || usage?.status == "rejected" {
            let reset = usage?.critical?.resetText.map { L(" Сброс: %@.", $0) } ?? ""
            return message + L("\nЛимит Claude исчерпан.") + reset
        }
        return message
    }

    // MARK: - Diagnostics

    /// A line for the post-mortem: an HTML comment in the session log, invisible when the Markdown
    /// is rendered. Without timings the 04.11.2026 call could not be analysed afterwards.
    private func diagnostic(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("<!-- \(f.string(from: Date())) \(text) -->")
        NSLog("Closy %@", text)
    }

    private func logTiming(_ a: Answer, _ outcome: String) {
        func span(_ from: Date?, _ to: Date?) -> String {
            guard let from, let to else { return "—" }
            return String(format: "%.1f s", to.timeIntervalSince(from))
        }
        diagnostic("\(a.id) \(a.mode.rawValue)/\(a.tier) \(outcome): speech end→request \(span(a.speechEnd, a.sentAt)), "
                   + "request→first text \(span(a.sentAt, a.firstText)), speech end→done \(span(a.speechEnd ?? a.sentAt, Date()))"
                   + (a.retries > 0 ? ", retried" : ""))
    }

    // MARK: - Overlay navigation

    private func select(_ id: String) {
        selectedAnswerID = id
        screenCleared = false
        pane = .answers // a new answer always wins over the transcript view
        scrollCommand = ScrollCommand(seq: scrollCommand.seq + 1, delta: 0, toTop: true)
    }

    func selectRelative(_ step: Int) {
        let v = visibleAnswers
        guard !v.isEmpty else { return }
        let cur = currentAnswer.flatMap { a in v.firstIndex { $0.id == a.id } } ?? v.count - 1
        let next = max(0, min(v.count - 1, cur + step))
        select(v[next].id)
    }

    func scroll(_ delta: CGFloat) {
        scrollCommand = ScrollCommand(seq: scrollCommand.seq + 1, delta: delta)
    }

    func stopAndClear() {
        autoTimer?.cancel()
        autoFireAt = nil
        for i in answers.indices where answers[i].state == .streaming {
            agent.cancel(id: answers[i].wire)
            answers[i].state = .cancelled
            payloads[answers[i].id] = nil
        }
        screenCleared = true
    }

    // MARK: - Settings

    /// Hidden: the hiding method from Settings → Stealth. Visible: no hiding at all, so every
    /// capture shows the windows like any other. Re-applies to the open windows at once.
    ///
    /// **The eye can never override a live share.** While a screen capture is actually running
    /// (`Stealth.captured`), Closy is hidden no matter what `visibleInShare` says. The eye's
    /// "show" only takes effect when nobody is capturing. `Stealth` enforces the same rule itself,
    /// so hiding does not depend on this method being called in time.
    func applyStealth() {
        let showInShare = visibleInShare && !Stealth.captured
        Stealth.mode = showInShare ? .off : (Stealth.Mode(rawValue: settings.stealthMode).flatMap { $0 == .off ? nil : $0 } ?? .sharing)
    }

    /// The eye on the overlay. A click hides; showing takes ⌥-click AND no capture running. The eye
    /// sits on the bar that drags the window, so a press meant to drag once switched Closy into a
    /// share (02.12.2026, a teacher saw the overlay in a Zoom share). Now showing is impossible
    /// while anyone is capturing the screen.
    func shareEyeClicked() {
        if visibleInShare { setVisibleInShare(false); return }
        if Stealth.captured {
            flash(L("Идёт демонстрация экрана — Closy показать нельзя"))
            return
        }
        guard NSEvent.modifierFlags.contains(.option) else {
            flash(L("Closy скрыт от демонстрации. Показать: ⌥ + клик по глазу"))
            return
        }
        setVisibleInShare(true)
    }

    func setVisibleInShare(_ on: Bool) {
        if on && Stealth.captured {
            flash(L("Идёт демонстрация экрана — Closy показать нельзя"))
            return
        }
        visibleInShare = on
        flash(on ? L("Closy ВИДНО на демонстрации экрана") : L("Closy скрыт от демонстрации экрана"))
    }

    func watchScreenCapture() { Stealth.onCapture = { [weak self] in self?.screenCaptureChanged($0) } }

    /// Someone started or stopped streaming the screen (Zoom, Meet, a recorder; see `Stealth`).
    /// On start, Closy drops the "visible" state and re-hides; it never stays in a live share.
    private func screenCaptureChanged(_ on: Bool) {
        let wasVisible = visibleInShare
        if on && visibleInShare { visibleInShare = false } // else the eye would pop back when it ends
        applyStealth() // enforce hidden now; Stealth also enforces it on its own
        diagnostic(on ? "screen capture started; Closy was \(wasVisible ? "VISIBLE, forced hidden" : "hidden")" : "screen capture stopped")
        guard on else { return }
        flash(wasVisible ? L("Идёт демонстрация экрана: Closy был виден, теперь скрыт")
                         : L("Идёт демонстрация экрана: Closy скрыт"))
    }

    private func settingsChanged(from old: AppSettings) {
        if old.uiLanguage != settings.uiLanguage { Loc.language = UILanguage(rawValue: settings.uiLanguage) ?? .uk }
        if old.stealthMode != settings.stealthMode { applyStealth() }
        if old.activeProfileID != settings.activeProfileID { newInterview() }
        if old.sttEngine != settings.sttEngine || (settings.sttEngine == "whisper" && old.sttModel != settings.sttModel) {
            Task { await loadSTT() }
        }
        if old.captureMic != settings.captureMic || old.captureSystem != settings.captureSystem || old.endpointMs != settings.endpointMs {
            if listening { restartListening() }
        }
        refreshPrompt()
    }
}
