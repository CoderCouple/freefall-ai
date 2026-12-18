import FFKit
import AVFoundation
import Speech

/// Push-to-talk speech recognition. Uses Apple's on-device recognizer when the language
/// supports it, so what you say doesn't leave the Mac before you choose to send it.
public final class Listener: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var latest = ""
    private var isFinal = false
    private var failure: String?
    private let lock = NSLock()

    /// Microphone level 0…1, for the listening animation.
    public var onLevel: ((Float) -> Void)?
    public var onPartial: ((String) -> Void)?

    public init() {}

    public var isOnDevice: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    /// Why listening can't start, in words the island can show; nil when ready.
    public static var permissionProblem: String? {
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { return "Microphone isn’t allowed. Open Setup Guide to turn it on." }
        if SFSpeechRecognizer.authorizationStatus() != .authorized { return "Speech Recognition isn’t allowed. Open Setup Guide to turn it on." }
        return nil
    }

    /// What went wrong in the last attempt, if recognition failed rather than heard silence.
    public var lastProblem: String? { lock.lock(); defer { lock.unlock() }; return failure }

    public static func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        return speech && mic
    }

    public func start() throws {
        stopEngine()
        guard let recognizer, recognizer.isAvailable else { throw ListenerError.unavailable }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        // Prefer on-device; never require it, since it fails outright when Dictation assets are missing.
        req.requiresOnDeviceRecognition = false
        req.addsPunctuation = true
        request = req
        set(""); lock.lock(); isFinal = false; failure = nil; lock.unlock()

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            self?.request?.append(buf)
            self?.onLevel?(Self.level(buf))
        }
        engine.prepare()
        try engine.start()
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                self.set(text)
                self.lock.lock(); self.isFinal = result.isFinal; self.lock.unlock()
                self.onPartial?(text)
            }
            if let error = error as NSError?, !(error.domain == "kAFAssistantErrorDomain" && error.code == 216) {  // 216 = cancelled by us
                self.lock.lock(); self.failure = Self.describe(error); self.isFinal = true; self.lock.unlock()
            }
        }
    }

    /// Stops listening and returns the final transcript (waits briefly for the last words).
    public func finish() async -> String {
        request?.endAudio()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        // Wait for the recognizer's final result (usually 100–400 ms), up to 1.5 s.
        for _ in 0..<30 {
            if finalArrived() { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let text = get()
        task?.cancel(); task = nil; request = nil
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func cancel() { stopEngine(); task?.cancel(); task = nil; request = nil }

    private func stopEngine() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }

    private static func describe(_ e: NSError) -> String {
        if e.domain == "kAFAssistantErrorDomain", e.code == 1101 || e.code == 1700 {
            return "Speech recognition is off. Turn on Dictation in System Settings › Keyboard."
        }
        if e.domain == "kAFAssistantErrorDomain", e.code == 1110 { return "I didn’t hear any speech. Hold right ⌥ while you talk." }
        return "Speech recognition failed: \(e.localizedDescription)"
    }

    private func finalArrived() -> Bool { lock.withLock { isFinal } }

    private func set(_ s: String) { lock.lock(); latest = s; lock.unlock() }
    private func get() -> String { lock.lock(); defer { lock.unlock() }; return latest }

    private static func level(_ buf: AVAudioPCMBuffer) -> Float {
        guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
        let rms = (sum / Float(buf.frameLength)).squareRoot()
        return min(1, rms * 12)
    }
}

public enum ListenerError: LocalizedError {
    case unavailable, message(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable: return "Speech recognition isn’t available. Check System Settings › Privacy & Security › Speech Recognition."
        case .message(let m): return m
        }
    }
}

/// Speaks answers with the system voice (fully local).
public final class Speaker: NSObject, @unchecked Sendable, SpeechOutput {
    private let synth = AVSpeechSynthesizer()

    public func say(_ text: String, voice: String = "") {
        stop()
        enqueue(text, voice: voice)
    }

    /// Adds a sentence after whatever is already being spoken, so speech can start
    /// on the first sentence while the rest of the answer is still streaming.
    public func enqueue(_ text: String, voice: String = "") {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice.isEmpty ? Self.bestVoice : (AVSpeechSynthesisVoice(identifier: voice) ?? Self.bestVoice)
        // Premium voices sound most natural at their own default pace; the basic ones a touch faster.
        u.rate = AVSpeechUtteranceDefaultSpeechRate * ((u.voice?.quality ?? .default) == .default ? 1.05 : 1.0)
        u.prefersAssistiveTechnologySettings = false
        synth.speak(u)
    }

    /// The most natural installed voice for the user's language: Premium, then Enhanced, then
    /// the system default. Re-read each time so a newly downloaded voice is used immediately.
    public static var bestVoice: AVSpeechSynthesisVoice? {
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        let region = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(lang) }
            // Novelty voices (Bells, Boing, Whisper…) are flagged; never pick them.
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
        func score(_ v: AVSpeechSynthesisVoice) -> Int {
            let q = v.quality == .premium ? 200 : v.quality == .enhanced ? 100 : 0
            return q + (v.language == region ? 10 : 0)
        }
        return candidates.max { score($0) < score($1) } ?? AVSpeechSynthesisVoice(language: region)
    }

    /// True when only the basic, robotic-sounding voices are installed.
    public static var onlyBasicVoices: Bool { (bestVoice?.quality ?? .default) == .default }

    public func stop() { if synth.isSpeaking { synth.stopSpeaking(at: .immediate) } }

    public var isSpeaking: Bool { synth.isSpeaking }

    public func enqueue(_ sentence: String) { enqueue(sentence, voice: "") }
}
