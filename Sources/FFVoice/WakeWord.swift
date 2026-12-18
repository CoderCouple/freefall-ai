import AVFoundation
import Foundation
import Speech

/// Listens in the background for "Octo…" so the user can start without a key. Recognition is
/// on-device only: an always-on microphone must never stream audio off the Mac. If this Mac
/// can't recognise speech locally, the wake word stays off and `problem` says why.
///
/// "Octo, open Chrome" → `onCommand("open Chrome")` once the user pauses.
/// "Octo" on its own   → `onWake()`, and the app listens for the question.
public final class WakeWord: @unchecked Sendable {
    public var onWake: (() -> Void)?
    public var onCommand: ((String) -> Void)?
    /// What follows the wake word while the user is still talking, for live feedback.
    public var onHeard: ((String) -> Void)?
    /// Open mode: every utterance counts, no wake word needed. Used while the agent works,
    /// so the user can steer it by just talking ("no, the other one", "stop").
    public let requiresWakeWord: Bool

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var running = false
    private var heard: String?          // text after the wake word, once it has been said
    private var lastChange = Date()
    private var started = Date()
    private var timer: Timer?

    public init(requiresWakeWord: Bool = true) { self.requiresWakeWord = requiresWakeWord }

    /// Why the wake word can't run here, or nil.
    public var problem: String? {
        if let p = Listener.permissionProblem { return p }
        guard let recognizer, recognizer.supportsOnDeviceRecognition else {
            return "“Octo” needs on-device speech recognition. Turn on Dictation in System Settings › Keyboard."
        }
        return nil
    }

    public var isRunning: Bool { running }

    /// Starts or pauses listening. Pause it while the app itself is listening or talking.
    public func setActive(_ on: Bool) {
        if on, !running, problem == nil { start() }
        if !on, running { stop() }
    }

    private func start() {
        guard let recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = true
        req.contextualStrings = ["Octo", "Octopod"]
        request = req
        heard = nil
        started = Date()
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak self] buf, _ in
            self?.request?.append(buf)
        }
        engine.prepare()
        do { try engine.start() } catch { input.removeTap(onBus: 0); return }
        running = true
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let text = result?.bestTranscription.formattedString {
                DispatchQueue.main.async { self.partial(text) }
            }
            if error != nil || result?.isFinal == true {
                DispatchQueue.main.async { self.restart() }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func stop() {
        timer?.invalidate(); timer = nil
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        heard = nil
    }

    /// A fresh recognition task: clears the transcript, and stays under the ~1 minute limit.
    private func restart() {
        guard running else { return }
        stop()
        start()
    }

    private func partial(_ text: String) {
        guard running, let after = requiresWakeWord ? Self.command(in: text) : text.trimmingCharacters(in: .whitespaces) else { return }
        if after != heard { heard = after; lastChange = Date(); onHeard?(after) }
    }

    private func tick() {
        guard running else { return }
        if let h = heard {
            // A pause after the wake word ends the request. Alone, give them a beat to go on.
            let pause = h.isEmpty ? 0.9 : 1.2
            guard Date().timeIntervalSince(lastChange) > pause else { return }
            stop()
            if h.isEmpty { if requiresWakeWord { onWake?() } } else { onCommand?(h) }
            if !requiresWakeWord { start() }      // keep listening for the next thing they say
            return
        }
        if Date().timeIntervalSince(started) > 50 { restart() }
    }

    /// The words after the last wake word ("" if it was said alone), or nil if it wasn't said.
    /// Speech often hears "Octo" as "Octa", "Okto" or "Otto"; "Octopod" counts too.
    public static func command(in transcript: String) -> String? {
        let pattern = #"(?i)\b(octopod|octopot|octo pod|octo|octa|okto|otto)\b[\s,.!?:]*"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = transcript as NSString
        guard let m = re.matches(in: transcript, range: NSRange(location: 0, length: ns.length)).last else { return nil }
        return ns.substring(from: m.range.location + m.range.length)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,")))
    }
}
