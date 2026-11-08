import AVFoundation
import Foundation

/// `Closy --transcribe <audio file> [--engine phonon|whisper] [--langs uk+en] [--model id]`: runs a file through the same
/// VAD and recognizer as a live call and prints each phrase with its language and latency, then all phrases
/// re-recognized as one piece, the way a question split by pauses is re-recognized before it is answered.
/// For checking recognition (and the uk/en folding) without a call.
enum TranscribeCLI {
    static func run(_ args: [String]) async -> Int32 {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let path = value("--transcribe") else { return 2 }
        let langs = value("--langs") ?? "uk+en"
        let model = value("--model") ?? AppSettings.load().sttModel

        let engine = value("--engine") ?? AppSettings.load().sttEngine
        let whisper = Transcriber()
        let phonon = PhononEngine()
        let t0 = Date()
        do {
            if engine == "phonon" {
                try await phonon.load { _, s in print("  " + s) }
            } else {
                try await whisper.load(model: model) { _, _ in }
            }
        } catch {
            print("load failed: \(error.localizedDescription)")
            return 1
        }
        print(String(format: "%@ loaded in %.1f s", engine == "phonon" ? PhononEngine.model : model, Date().timeIntervalSince(t0)))

        let samples: [Float]
        do { samples = try read(URL(fileURLWithPath: path)) } catch {
            print("read failed: \(error.localizedDescription)")
            return 1
        }

        var phrases: [[Float]] = []
        let seg = Segmenter()
        seg.onEvent = { if case .final(let s) = $0 { phrases.append(s) } }
        seg.feed(samples)
        seg.feed([Float](repeating: 0, count: Int(kSampleRate * 2))) // trailing silence closes the last phrase

        for (i, p) in phrases.enumerated() {
            let start = Date()
            let r = engine == "phonon"
                ? await phonon.transcribe(p, languages: langs, hints: "", final: true)
                : await whisper.transcribe(p, languages: langs, hints: "", final: true)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            print(String(format: "#%d  %.1f s audio  %4d ms  [%@]  %@", i + 1, Double(p.count) / kSampleRate, ms,
                         r?.language ?? "?", r?.text ?? "(dropped)"))
        }
        // The live path re-recognizes a question split by pauses as one piece (`QuestionAudio`).
        if phrases.count > 1 {
            let joined = QuestionAudio.join(phrases)
            let start = Date()
            let r = engine == "phonon"
                ? await phonon.transcribe(joined, languages: langs, hints: "", final: true)
                : await whisper.transcribe(joined, languages: langs, hints: "", final: true)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            print(String(format: "as one piece  %.1f s audio  %4d ms  [%@]  %@", Double(joined.count) / kSampleRate, ms,
                         r?.language ?? "?", r?.text ?? "(dropped)"))
        }
        phonon.unload()
        return 0
    }

    static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: buf)
        guard let rs = Resampler(input: file.processingFormat) else { return [] }
        return rs.convert(buf)
    }
}
