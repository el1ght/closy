import Foundation
import WhisperKit

/// Whisper on CoreML / Neural Engine (WhisperKit). One phrase at a time.
///
/// Language: per final phrase Whisper detects the language, then it is folded into the allowed
/// set. Whisper often hears Ukrainian as Russian (or Belarusian, Polish…), so with "uk+en" any
/// Slavic guess becomes `uk` and anything else `en`. Partials reuse the last language.
actor Transcriber {
    private var kit: WhisperKit?
    private(set) var loadedModel: String?
    private var lastLanguage: String?

    static var models: [(id: String, title: String)] { [
        ("large-v3-v20240930_626MB", L("large-v3 turbo, 626 МБ: точнее (рекомендую)")),
        ("small_216MB", L("small, 216 МБ: быстрее, слабее на терминах")),
    ] }

    private static let slavic: Set<String> = ["uk", "ru", "be", "pl", "bg", "sr", "hr", "sk", "cs", "mk", "sl", "bs"]

    var isLoaded: Bool { kit != nil }

    // Actor methods are reentrant at every `await`; this keeps Whisper calls strictly one at a
    // time and in arrival order (final phrases must come out in the order they were spoken).
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) } // ownership is handed over by release()
    }
    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    func load(model: String, progress: @escaping @Sendable (Double, String) -> Void) async throws {
        if loadedModel == model, kit != nil { return }
        kit = nil
        loadedModel = nil
        progress(0, L("модель распознавания: проверка"))
        let folder = try await WhisperKit.download(variant: model, downloadBase: AppPaths.models) { p in
            progress(p.fractionCompleted * 0.85, L("скачивание модели %@%%", "\(Int(p.fractionCompleted * 100))"))
        }
        progress(0.9, L("подготовка модели (первый запуск: до пары минут)"))
        let config = WhisperKitConfig(modelFolder: folder.path, verbose: false, logLevel: .error,
                                      prewarm: true, load: true, download: false)
        let k = try await WhisperKit(config)
        // The first inference pays for Neural Engine warm-up (~2 s); do it now, not on the first question.
        let noise = (0..<Int(kSampleRate)).map { _ in Float.random(in: -0.001...0.001) }
        _ = try? await k.transcribe(audioArray: noise, decodeOptions: DecodingOptions(language: "en", withoutTimestamps: true))
        kit = k
        loadedModel = model
        progress(1, L("готово"))
    }

    func unload() { kit = nil; loadedModel = nil }

    /// - languages: "uk+en", "uk", "en", "ru+en", "auto"
    ///
    /// Final phrases with several allowed languages decode once with in-pass detection (same
    /// encoder output, no extra pass); only when Whisper's guess is outside the allowed set (e.g.
    /// "ru" for Ukrainian speech) the phrase is decoded again with the folded language.
    func transcribe(_ samples: [Float], languages: String, hints: String, final: Bool) async -> (text: String, language: String?)? {
        await acquire()
        defer { release() }
        guard let kit, samples.count > Int(kSampleRate * 0.3) else { return nil }
        let allowed = languages.split(separator: "+").map(String.init).filter { $0 != "auto" }

        var language: String?
        if allowed.count == 1 {
            language = allowed[0]
        } else if !final {
            language = lastLanguage ?? allowed.first
        }

        guard var result = await decode(kit, samples, language: language, hints: hints, final: final) else { return nil }
        if language == nil, !allowed.isEmpty, !allowed.contains(result.language) {
            let folded = fold(result.language, allowed: allowed)
            if let folded, let again = await decode(kit, samples, language: folded, hints: hints, final: final) {
                result = again
            }
        }
        guard !result.text.isEmpty, !Self.isHallucination(result.text) else { return nil }
        if final { lastLanguage = result.language }
        return (result.text, result.language)
    }

    private func decode(_ kit: WhisperKit, _ samples: [Float], language: String?, hints: String, final: Bool) async -> (text: String, language: String)? {
        var options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: language,
            temperature: 0,
            temperatureFallbackCount: final ? 2 : 0,
            usePrefillPrompt: language != nil,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            suppressBlank: true,
            compressionRatioThreshold: 2.4,
            logProbThreshold: -1.0,
            noSpeechThreshold: 0.6
        )
        if !hints.isEmpty, let tok = kit.tokenizer {
            let tokens = tok.encode(text: " " + hints).filter { $0 < tok.specialTokens.specialTokenBegin }
            if !tokens.isEmpty { options.promptTokens = Array(tokens.suffix(120)) }
        }
        guard let results = try? await kit.transcribe(audioArray: samples, decodeOptions: options) else { return nil }
        let segments = results.flatMap(\.segments).filter { !($0.noSpeechProb > 0.6 && $0.avgLogprob < -0.7) }
        let text = Self.clean(segments.map(\.text).joined(separator: " "))
        return (text, language ?? results.first?.language ?? "")
    }

    private func fold(_ detected: String, allowed: [String]) -> String? {
        guard !allowed.isEmpty else { return detected }
        if allowed.contains(detected) { return detected }
        if Self.slavic.contains(detected), let s = allowed.first(where: { Self.slavic.contains($0) }) { return s }
        return allowed.first(where: { !Self.slavic.contains($0) }) ?? allowed.first
    }

    private static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whisper's classic inventions on silence and noise (subtitle credits and outros).
    private static let junk = [
        "дякую за перегляд", "субтитр", "продовження буде", "підписуйтесь", "ставте лайк",
        "спасибо за просмотр", "продолжение следует", "dimatorzok", "редактор субтитров", "подписывайтесь",
        "thank you for watching", "thanks for watching", "please subscribe", "like and subscribe", "amara.org",
    ]

    private static func isHallucination(_ text: String) -> Bool {
        let t = text.lowercased()
        if junk.contains(where: { t.contains($0) }) { return true }
        let letters = t.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        if letters < 2 { return true }
        return ["you", "you.", "thank you.", "дякую."].contains(t)
    }
}
