import AVFoundation
import Foundation

/// Anything that can speak Freefall's replies, one sentence at a time.
@MainActor
public protocol SpeechOutput: AnyObject {
    func enqueue(_ sentence: String)
    func stop()
}

/// ElevenLabs Flash v2.5 over HTTP streaming, raw 24 kHz PCM played as it arrives, so the
/// first word starts ~0.1–0.3 s after the sentence is ready. Sentences play strictly in order.
/// Only the reply text is sent to ElevenLabs, never the screen. Falls back to the Mac voice
/// for any sentence that fails.
@MainActor
public final class ElevenLabsVoice: SpeechOutput {
    nonisolated public static let defaultVoiceID = "JBFqnCBsd6RMkjVDRZzb"   // George, a pre-made voice every plan can use
    nonisolated static let sampleRate = 24_000.0

    private let apiKey: String
    private let voiceID: String
    private let fallback: Speaker
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    public init(apiKey: String, voiceID: String = ElevenLabsVoice.defaultVoiceID, fallback: Speaker) {
        self.apiKey = apiKey
        self.voiceID = voiceID.isEmpty ? Self.defaultVoiceID : voiceID
        self.fallback = fallback
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    public func enqueue(_ sentence: String) {
        queue.append(sentence)
        if worker == nil { worker = Task { await drain(generation) } }
    }

    public func stop() {
        generation += 1
        queue.removeAll()
        worker?.cancel(); worker = nil
        player.stop()
        fallback.stop()
    }

    /// Warms the TLS connection while the user is still talking.
    public func warmUp() {
        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/models")!)
        req.httpMethod = "HEAD"
        Task.detached { _ = try? await Self.session.data(for: req) }
    }

    private func drain(_ gen: Int) async {
        defer { if gen == generation { worker = nil } }
        while gen == generation, !queue.isEmpty {
            let sentence = queue.removeFirst()
            do {
                try await stream(sentence, gen: gen)
            } catch {
                if Task.isCancelled || gen != generation { return }
                fallback.enqueue(sentence)          // keep talking even if the cloud call fails
            }
        }
    }

    private func stream(_ text: String, gen: Int) async throws {
        var url = URLComponents(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceID)/stream")!
        url.queryItems = [URLQueryItem(name: "output_format", value: "pcm_24000")]
        var req = URLRequest(url: url.url!)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": text,
            "model_id": "eleven_flash_v2_5",
            "voice_settings": ["stability": 0.45, "similarity_boost": 0.8],
        ])
        let (bytes, resp) = try await Self.session.bytes(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        if !engine.isRunning { try engine.start() }
        if !player.isPlaying { player.play() }

        // Schedule ~100 ms of audio at a time as bytes arrive.
        var pending = Data()
        let chunk = Int(Self.sampleRate / 10) * 2
        // Buffers on one player node play strictly in order, so the next sentence's audio
        // simply queues behind this one; no need to wait for playback here.
        for try await byte in bytes {
            if gen != generation { return }
            pending.append(byte)
            if pending.count >= chunk {
                schedule(pending.prefix(chunk))
                pending.removeFirst(chunk)
            }
        }
        if pending.count >= 2 { schedule(pending.prefix(pending.count & ~1)) }
    }

    /// 16-bit little-endian PCM → float buffer on the player.
    @discardableResult
    private func schedule(_ data: Data) -> AVAudioPCMBuffer? {
        let data = Data(data)   // re-base the slice so byte offsets start at 0
        let frames = data.count / 2
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        buf.frameLength = AVAudioFrameCount(frames)
        let out = buf.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: s[i])) / 32768 }
        }
        player.scheduleBuffer(buf)
        return buf
    }
}
