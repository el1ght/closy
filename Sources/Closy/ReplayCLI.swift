import Combine
import Foundation

/// `Closy --replay <audio file>`: plays a recording of the interviewer through the live pipeline
/// (segmenter, question drafts with re-recognition, adaptive wait, auto answers from the real
/// agent) in real time and prints the timeline: what was heard, how long it waited, when each
/// request went out, the first token, how the model understood the question, skips and retries.
/// No audio taps, no session log, no settings are written.
@MainActor
enum ReplayCLI {
    static func run(_ args: [String]) async -> Int32 {
        guard let i = args.firstIndex(of: "--replay"), args.indices.contains(i + 1) else { return 2 }
        let samples: [Float]
        do { samples = try TranscribeCLI.read(URL(fileURLWithPath: args[i + 1])) } catch {
            print("read failed: \(error.localizedDescription)")
            return 1
        }
        let st = AppState.shared
        st.replayMode = true
        st.boot()
        let t0 = Date()
        while !(st.sttReady && st.agentReady) {
            if Date().timeIntervalSince(t0) > 180 { print("not ready in time: stt=\(st.sttReady) agent=\(st.agentReady)"); return 1 }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        try? await Task.sleep(nanoseconds: 5_000_000_000) // let the fast session warm up
        print(String(format: "ready in %.1f s; %.1f s of audio, pause %d ms", Date().timeIntervalSince(t0),
                     Double(samples.count) / kSampleRate, st.settings.pauseMs))

        let start = Date()
        func at() -> String { String(format: "%6.2f s", Date().timeIntervalSince(start)) }
        var bag = Set<AnyCancellable>()
        st.$questionText.removeDuplicates().sink { q in if let q { print("\(at())  question: «\(q)»") } }.store(in: &bag)
        st.$autoFireAt.removeDuplicates().sink { d in
            if let d { print("\(at())  waiting \(Int(d.timeIntervalSinceNow * 1000)) ms") }
        }.store(in: &bag)
        st.$lastSkip.sink { s in if let s { print("\(at())  SKIPPED «\(s.question)»: \(s.reason)") } }.store(in: &bag)
        var seen: [String: (wire: String, visible: Bool, understood: Bool, state: Answer.State)] = [:]
        st.$answers.sink { list in
            for a in list {
                var s = seen[a.id] ?? (wire: "", visible: false, understood: false, state: .streaming)
                if seen[a.id] == nil { print("\(at())  → request \(a.id) [\(a.mode.rawValue), \(a.tier)]: «\(a.question)»") }
                if a.wire != s.wire && !s.wire.isEmpty { print("\(at())    retry after a stall (\(a.wire))") }
                s.wire = a.wire
                if !s.visible && a.visible && !a.text.isEmpty { s.visible = true; print("\(at())    first text \(a.id)") }
                if !s.understood, let u = a.understood, a.text.contains("\n") { s.understood = true; print("\(at())    understood as: «\(u)»") }
                if s.state == .streaming && a.state != .streaming {
                    let first = a.body.split(separator: "\n").prefix(4).joined(separator: " | ")
                    print("\(at())    \(a.state) \(a.id), first token \(a.ttft) ms: \(first.prefix(220))")
                }
                s.state = a.state
                seen[a.id] = s
            }
        }.store(in: &bag)

        await st.replay(samples)
        await st.replay([Float](repeating: 0, count: Int(kSampleRate * 2)))
        // Until nothing is pending for 3 s (at most 60 s).
        var quiet = Date()
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let busy = st.autoFireAt != nil || st.answers.contains { $0.state == .streaming }
            if busy { quiet = Date() } else if Date().timeIntervalSince(quiet) > 3 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        print("\(at())  end")
        bag.removeAll()
        st.shutdown()
        try? await Task.sleep(nanoseconds: 500_000_000)
        return 0
    }
}
