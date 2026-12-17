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
    private let lock = NSLock()

    /// Microphone level 0…1, for the listening animation.
    public var onLevel: ((Float) -> Void)?
    public var onPartial: ((String) -> Void)?

    public init() {}

    public var isOnDevice: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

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
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        req.addsPunctuation = true
        request = req
        set("")

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            self?.request?.append(buf)
            self?.onLevel?(Self.level(buf))
        }
        engine.prepare()
        try engine.start()
        task = recognizer.recognitionTask(with: req) { [weak self] result, _ in
            guard let self, let result else { return }
            let text = result.bestTranscription.formattedString
            self.set(text)
            self.onPartial?(text)
        }
    }

    /// Stops listening and returns the final transcript (waits briefly for the last words).
    public func finish() async -> String {
        request?.endAudio()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? await Task.sleep(nanoseconds: 350_000_000)
        let text = get()
        task?.cancel(); task = nil; request = nil
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func cancel() { stopEngine(); task?.cancel(); task = nil; request = nil }

    private func stopEngine() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }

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
    case unavailable
    public var errorDescription: String? { "Speech recognition isn't available. Check Settings › Privacy › Speech Recognition." }
}

/// Speaks answers with the system voice (fully local).
public final class Speaker: NSObject, @unchecked Sendable {
    private let synth = AVSpeechSynthesizer()

    public func say(_ text: String, voice: String = "") {
        stop()
        enqueue(text, voice: voice)
    }

    /// Adds a sentence after whatever is already being spoken, so speech can start
    /// on the first sentence while the rest of the answer is still streaming.
    public func enqueue(_ text: String, voice: String = "") {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice.isEmpty ? AVSpeechSynthesisVoice(language: Locale.current.identifier) : AVSpeechSynthesisVoice(identifier: voice)
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        synth.speak(u)
    }

    public func stop() { if synth.isSpeaking { synth.stopSpeaking(at: .immediate) } }
}
