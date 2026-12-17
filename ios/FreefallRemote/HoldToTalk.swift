import AVFoundation
import Foundation
import Observation
import Speech

/// Push-to-talk with on-device speech recognition (audio never leaves the phone).
@MainActor
@Observable
final class HoldToTalk {
    private(set) var transcript = ""
    private(set) var isRecording = false
    private(set) var unavailableReason: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var isFinal = false

    /// Asks for speech + microphone access the first time the user holds the mic, not at launch.
    func authorize() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized,
           AVAudioApplication.shared.recordPermission == .granted { return true }
        let speech = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard speech == .authorized else { unavailableReason = "Speech recognition is off in Settings"; return false }
        guard await AVAudioApplication.requestRecordPermission() else { unavailableReason = "Microphone access is off in Settings"; return false }
        return true
    }

    func start() {
        guard !isRecording else { return }
        guard let recognizer, recognizer.isAvailable else { unavailableReason = "Speech recognition unavailable"; return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
            self.request = request
            transcript = ""
            isFinal = false

            let input = engine.inputNode
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()
            isRecording = true

            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let done = (result?.isFinal ?? false) || error != nil
                Task { @MainActor in
                    guard let self else { return }
                    if let text { self.transcript = text }
                    if done { self.isFinal = true }
                }
            }
        } catch {
            unavailableReason = "Couldn't start the microphone"
            teardown()
        }
    }

    /// Stops listening and returns the final transcript (waits briefly for the recognizer).
    func finish() async -> String {
        guard isRecording else { return transcript }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        isRecording = false
        for _ in 0..<50 where !isFinal { try? await Task.sleep(nanoseconds: 20_000_000) }
        teardown()
        return transcript
    }

    private func teardown() {
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        task?.cancel()
        task = nil
        request = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
