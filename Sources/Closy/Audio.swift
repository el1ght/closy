import AVFoundation
import CoreAudio
import AudioToolbox

/// 16 kHz mono float, what Whisper wants.
let kSampleRate: Double = 16_000

/// Converts any PCM format to 16 kHz mono float32.
final class Resampler {
    private let converter: AVAudioConverter
    private let input: AVAudioFormat
    private let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: kSampleRate, channels: 1, interleaved: false)!

    init?(input: AVAudioFormat) {
        guard let c = AVAudioConverter(from: input, to: output) else { return nil }
        c.downmix = true
        converter = c
        self.input = input
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * kSampleRate / input.sampleRate + 64)
        guard capacity > 0, let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let ch = out.floatChannelData, out.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
    }
}

private func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else {
        throw NSError(domain: "Closy.Audio", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(what) (OSStatus \(status))"])
    }
}

private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}

/// System audio (the interviewer) through a Core Audio process tap (macOS 14.2+). Only needs the
/// "System Audio Recording" permission, no screen recording, and does not touch the call itself:
/// the tap is `.unmuted`, the user keeps hearing everything.
final class SystemAudioTap {
    var onSamples: (([Float]) -> Void)?
    var onError: ((String) -> Void)?
    /// What the tap did (its format at start, a rate change it caught, a rebuild), for the session log.
    var onNote: ((String) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// The format the IOProc reads buffers as, and its converter. The device can change rate under
    /// a running tap without changing the default output: AirPods go from 48 kHz (A2DP) to 24 kHz
    /// (HFP) when the call app opens their mic. On 04.11.2026 that happened 0.4 s after the tap
    /// started; the converter stayed at 48 kHz, the interviewer reached Phonon at double speed and
    /// came out as Polish/French/Spanish noise for 6 minutes. So the format is re-read on change
    /// notifications, and the delivered rate is measured as a fallback (`checkRate`).
    private var format: AVAudioFormat?
    private var resampler: Resampler?
    private let queue = DispatchQueue(label: "closy.tap", qos: .userInteractive)
    private var listeners: [(object: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []
    private(set) var running = false
    // Delivered-rate measurement; touched on `queue` only.
    private var rateWindowStart: TimeInterval = 0
    private var rateLastBuffer: TimeInterval = 0
    private var rateFrames: Double = 0

    func start() throws {
        guard !running else { return }
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "Closy"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), L("Не удалось создать audio tap"))
        tapID = tap

        do {
            try setFormat(try Self.tapFormat(tapID))

            let outputUID = try Self.defaultOutputUID()
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Closy Tap",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
            ]
            var agg = AudioObjectID(kAudioObjectUnknown)
            try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &agg), "Aggregate device")
            aggregateID = agg

            rateWindowStart = 0
            try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
                self?.process(input)
            }, "IOProc")
            try check(AudioDeviceStart(aggregateID, procID), L("Старт захвата"))
        } catch {
            teardown()
            throw error
        }
        running = true
        watch()
        onNote?("system audio: " + Self.describe(format))
    }

    func stop() {
        unwatch()
        teardown()
        running = false
    }

    /// Start and stop for the app run here, off the main thread: creating a process tap waits for
    /// the System Audio Recording permission, 90 s when it is not granted (after every ad-hoc
    /// rebuild), and on the main thread that froze the whole overlay for those 90 s (04.11.2026).
    /// A queue of its own, not the IO queue, so stopping the device never waits on itself.
    private let control = DispatchQueue(label: "closy.tap.control", qos: .userInitiated)

    func startAsync(_ done: @escaping (Error?) -> Void) {
        control.async {
            do { try self.start(); done(nil) } catch { done(error) }
        }
    }

    func stopAsync() {
        control.async { self.stop() }
    }

    private func process(_ input: UnsafePointer<AudioBufferList>) {
        guard let format, let rs = resampler,
              let buf = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
        checkRate(Double(buf.frameLength), assumed: format.sampleRate)
        let samples = rs.convert(buf)
        if !samples.isEmpty { onSamples?(samples) }
    }

    private func setFormat(_ asbd: AudioStreamBasicDescription) throws {
        var asbd = asbd
        guard let f = AVAudioFormat(streamDescription: &asbd), let rs = Resampler(input: f) else {
            throw NSError(domain: "Closy.Audio", code: -1, userInfo: [NSLocalizedDescriptionKey: L("Неподдерживаемый формат звука")])
        }
        format = f
        resampler = rs
    }

    /// Counts the frames the device really delivers over 3 s windows. A rate far from the one the
    /// converter assumes means the device switched under the tap; the format is then re-read, and
    /// if the tap still reports the old rate, the measured one (rounded to a standard rate) is used.
    private func checkRate(_ frames: Double, assumed: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        defer { rateLastBuffer = now }
        // The first buffer, or a gap (IO paused while the device reconfigures), starts a new window.
        if rateWindowStart == 0 || now - rateLastBuffer > 0.25 {
            rateWindowStart = now
            rateFrames = 0
            return
        }
        rateFrames += frames
        let span = now - rateWindowStart
        guard span >= 3 else { return }
        let measured = rateFrames / span
        rateWindowStart = now
        rateFrames = 0
        guard abs(measured - assumed) / assumed > 0.15 else { return }
        reloadFormat(String(format: "the device delivers %.0f Hz, the converter expected %.0f", measured, assumed), measured: measured)
    }

    /// Re-reads the tap's format and rebuilds the converter if it changed (on `queue`).
    private func reloadFormat(_ reason: String, measured: Double? = nil) {
        guard running, var asbd = try? Self.tapFormat(tapID) else { return }
        if let measured, abs(measured - asbd.mSampleRate) / asbd.mSampleRate > 0.15 {
            asbd.mSampleRate = Self.standardRate(near: measured)
        }
        var probe = asbd
        guard let next = AVAudioFormat(streamDescription: &probe), next != format else { return }
        let before = Self.describe(format)
        do { try setFormat(asbd) } catch { onError?(error.localizedDescription); return }
        rateWindowStart = 0
        onNote?("system audio: \(reason); \(before) → \(Self.describe(format))")
    }

    /// Default output changed (headphones plugged in, AirPods connected): rebuild on the new device.
    private func rebuild(_ reason: String) {
        guard running else { return }
        unwatch()
        teardown()
        running = false
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            do { try self.start(); self.onNote?("system audio restarted: \(reason)") } catch { self.onError?(error.localizedDescription) }
        }
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
    }

    /// Listeners (called on `queue`): a new default output rebuilds the tap; a format or rate
    /// change of the tap or the aggregate re-reads the format.
    private func watch() {
        let watched: [(AudioObjectID, AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = [
            (AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
             { [weak self] _, _ in self?.rebuild("output device changed") }),
            (tapID, kAudioTapPropertyFormat, { [weak self] _, _ in self?.reloadFormat("tap format changed") }),
            (aggregateID, kAudioDevicePropertyNominalSampleRate, { [weak self] _, _ in self?.reloadFormat("device sample rate changed") }),
        ]
        for (object, selector, block) in watched {
            var addr = address(selector)
            if AudioObjectAddPropertyListenerBlock(object, &addr, queue, block) == noErr {
                listeners.append((object, addr, block))
            }
        }
    }

    private func unwatch() {
        for l in listeners {
            var addr = l.address
            AudioObjectRemovePropertyListenerBlock(l.object, &addr, queue, l.block)
        }
        listeners.removeAll()
    }

    private static func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var addr = address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd), L("Формат tap"))
        return asbd
    }

    private static func standardRate(near hz: Double) -> Double {
        [8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
            .min { abs($0 - hz) < abs($1 - hz) }!
    }

    private static func describe(_ f: AVAudioFormat?) -> String {
        guard let f else { return "no format" }
        return String(format: "%.0f Hz, %d ch", f.sampleRate, f.channelCount)
    }

    private static func defaultOutputUID() throws -> String {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device), L("Устройство вывода"))
        var uidAddr = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try check(AudioObjectGetPropertyData(device, &uidAddr, 0, nil, &size, &uid), L("UID устройства вывода"))
        guard let s = uid?.takeRetainedValue() else { throw NSError(domain: "Closy.Audio", code: -2) }
        return s as String
    }
}

/// The candidate's own microphone (optional).
final class MicCapture {
    var onSamples: (([Float]) -> Void)?
    private let engine = AVAudioEngine()
    private(set) var running = false

    func start() throws {
        guard !running else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let rs = Resampler(input: format) else {
            throw NSError(domain: "Closy.Audio", code: -3, userInfo: [NSLocalizedDescriptionKey: L("Микрофон недоступен")])
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buf, _ in
            let s = rs.convert(buf)
            if !s.isEmpty { self?.onSamples?(s) }
        }
        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
    }
}

/// Energy VAD that cuts the stream into phrases. Emits `speechStart` (so a pending auto-answer
/// can wait for the rest of the question), periodic `partial` buffers of the open phrase for the
/// live line, and `final` when `endpointMs` of silence closes the phrase.
final class Segmenter {
    enum Event {
        case speechStart
        case partial([Float])
        case final([Float])
        /// Voice activity that ended without enough speech for a phrase (a cough, a click): whoever
        /// held something back on `speechStart` must pick it up again.
        case discarded
    }

    var onEvent: ((Event) -> Void)?
    var endpointMs = 700
    /// Draft decodes share the Neural Engine with final ones, so they are sparse: a draft that is
    /// still running when the phrase ends delays the final text (and the answer).
    var partialEveryMs = 2000
    var minPartialSec = 1.5
    var maxPhraseSec = 25.0

    private let frame = 320 // 20 ms
    private let preRollFrames = 15 // 300 ms
    private let minSpeechFrames = 15 // 300 ms of voiced frames, else noise
    private var pending: [Float] = []
    private var preRoll: [[Float]] = []
    private var phrase: [Float] = []
    private var inSpeech = false
    private var voicedRun = 0
    private var voicedTotal = 0
    private var silence = 0
    private var sincePartial = 0
    private var noise: Float = 0.002

    func feed(_ samples: [Float]) {
        pending.append(contentsOf: samples)
        var offset = 0
        while pending.count - offset >= frame {
            process(Array(pending[offset..<offset + frame]))
            offset += frame
        }
        if offset > 0 { pending.removeFirst(offset) }
    }

    func reset() {
        pending.removeAll(); preRoll.removeAll(); phrase.removeAll()
        inSpeech = false; voicedRun = 0; voicedTotal = 0; silence = 0; sincePartial = 0
    }

    private func process(_ f: [Float]) {
        var sum: Float = 0
        for s in f { sum += s * s }
        let rms = (sum / Float(f.count)).squareRoot()
        let threshold = max(0.0045, noise * 3.2)
        let voiced = rms > threshold

        if !inSpeech {
            if !voiced { noise = noise * 0.97 + rms * 0.03 }
            preRoll.append(f)
            if preRoll.count > preRollFrames { preRoll.removeFirst() }
            voicedRun = voiced ? voicedRun + 1 : 0
            if voicedRun >= 3 {
                inSpeech = true
                phrase = preRoll.flatMap { $0 }
                preRoll.removeAll()
                voicedTotal = voicedRun
                silence = 0
                sincePartial = 0
                onEvent?(.speechStart)
            }
            return
        }

        phrase.append(contentsOf: f)
        if voiced { silence = 0; voicedTotal += 1 } else { silence += 1 }
        sincePartial += 20
        if sincePartial >= partialEveryMs && Double(phrase.count) >= kSampleRate * minPartialSec && silence == 0 {
            sincePartial = 0
            onEvent?(.partial(phrase))
        }
        let tooLong = Double(phrase.count) / kSampleRate >= maxPhraseSec
        if silence * 20 >= endpointMs || tooLong {
            if voicedTotal >= minSpeechFrames {
                // Drop most of the trailing silence; keep 200 ms.
                let keep = max(0, phrase.count - max(0, silence - 10) * frame)
                onEvent?(.final(Array(phrase.prefix(keep))))
            } else {
                onEvent?(.discarded)
            }
            inSpeech = false
            phrase.removeAll()
            voicedRun = 0
            voicedTotal = 0
            silence = 0
        }
    }
}

/// Audio of a question that pauses split into several phrases. Each phrase alone gives the
/// recognizer little context (a fragment like "a rate limiter" or a mumbled word); the phrases
/// joined with short gaps are re-recognized as one piece before the question is answered.
enum QuestionAudio {
    static let gapSec = 0.25

    static func join(_ phrases: [[Float]]) -> [Float] {
        let gap = [Float](repeating: 0, count: Int(kSampleRate * gapSec))
        var out: [Float] = []
        for (i, p) in phrases.enumerated() {
            if i > 0 { out.append(contentsOf: gap) }
            out.append(contentsOf: p)
        }
        return out
    }
}
