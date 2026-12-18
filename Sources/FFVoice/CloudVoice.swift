import AVFoundation
import Foundation
import FFKit

/// Anything that can speak Freefall's replies, one sentence at a time.
@MainActor
public protocol SpeechOutput: AnyObject {
    func enqueue(_ sentence: String)
    func stop()
}

/// A neural voice that turns a sentence into 24 kHz 16-bit mono PCM, delivered in chunks.
public protocol VoiceProvider: Sendable {
    var name: String { get }
    /// How long to skip this provider after a failure, so a dead server or an empty
    /// account doesn't add a timeout to every sentence.
    var cooldown: TimeInterval { get }
    func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error>
    func warmUp() async
}

/// Speaks through the first provider that works: by default Kokoro on this Mac, then
/// ElevenLabs, then the system voice. Sentences play strictly in order, each starting as
/// soon as its audio arrives.
@MainActor
public final class VoiceChain: SpeechOutput {
    private let providers: [VoiceProvider]
    private let fallback: Speaker
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0
    private var resting: [String: Date] = [:]
    /// Buffers scheduled but not yet played: > 0 means audio is coming out right now.
    private var pending = 0

    /// True while Freefall's voice is audible (neural or system voice).
    public var isSpeaking: Bool { pending > 0 || fallback.isSpeaking }

    public init(providers: [VoiceProvider], fallback: Speaker) {
        self.providers = providers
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
        pending = 0
        fallback.stop()
    }

    public func warmUp() {
        for p in providers { Task.detached { await p.warmUp() } }
    }

    private func drain(_ gen: Int) async {
        defer { if gen == generation { worker = nil } }
        while gen == generation, !queue.isEmpty {
            let sentence = queue.removeFirst()
            var spoken = false
            for p in providers where (resting[p.name] ?? .distantPast) < Date() {
                do {
                    spoken = try await play(p.synthesize(sentence), gen: gen)
                    if spoken { break }
                } catch {
                    if Task.isCancelled || gen != generation { return }
                    Log.voiceError("\(p.name) failed, trying the next voice: \(error.localizedDescription)")
                    resting[p.name] = Date().addingTimeInterval(p.cooldown)
                }
            }
            if !spoken, gen == generation { fallback.enqueue(sentence) }
        }
    }

    /// Schedules PCM chunks as they arrive. Returns false if no audio came back.
    private func play(_ chunks: AsyncThrowingStream<Data, Error>, gen: Int) async throws -> Bool {
        var any = false
        var carry = Data()
        for try await chunk in chunks {
            if gen != generation { return true }
            if !engine.isRunning { try engine.start() }
            if !player.isPlaying { player.play() }
            carry.append(chunk)
            let even = carry.count & ~1
            if even > 0 {
                schedule(carry.prefix(even))
                carry = Data(carry.dropFirst(even))
                any = true
            }
        }
        return any
    }

    /// 16-bit little-endian PCM → float buffer on the player. Buffers play in order.
    private func schedule(_ slice: Data) {
        let data = Data(slice)
        let frames = data.count / 2
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        let out = buf.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: s[i])) / 32768 }
        }
        pending += 1
        let gen = generation
        player.scheduleBuffer(buf) { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == gen, self.pending > 0 else { return }
                self.pending -= 1
            }
        }
    }
}

enum VoiceError: LocalizedError {
    case http(Int, String), badAudio
    var errorDescription: String? {
        switch self {
        case .http(let code, let body): return "HTTP \(code): \(body.prefix(300))"
        case .badAudio: return "unreadable audio"
        }
    }
}

let voiceSession: URLSession = {
    let c = URLSessionConfiguration.default
    c.timeoutIntervalForRequest = 20
    return URLSession(configuration: c)
}()

// MARK: - Kokoro (local)

/// Kokoro-82M running on this Mac through a local mlx-audio server. Free, private, offline,
/// and on Apple silicon a sentence takes ~0.1 s. See scripts/install-kokoro.sh.
public struct KokoroVoice: VoiceProvider {
    public static let defaultVoice = "bm_daniel"
    public static let port = 8723
    public let name = "Kokoro"
    public let cooldown: TimeInterval = 20
    let voice: String
    let endpoint = URL(string: "http://127.0.0.1:\(KokoroVoice.port)/v1/audio/speech")!

    public init(voice: String = KokoroVoice.defaultVoice) { self.voice = voice.isEmpty ? Self.defaultVoice : voice }

    func request(_ text: String) throws -> URLRequest {
        var req = URLRequest(url: endpoint, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        // British voices start with "b", American with "a"; Kokoro needs the matching language.
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "mlx-community/Kokoro-82M-bf16", "input": text, "voice": voice,
            "lang_code": voice.hasPrefix("b") ? "b" : "a", "response_format": "wav",
        ])
        return req
    }

    public func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { c in
            let t = Task {
                do {
                    let (data, resp) = try await voiceSession.data(for: request(text))
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else { throw VoiceError.http(status, String(decoding: data, as: UTF8.self)) }
                    guard let pcm = Self.pcm(fromWAV: data), !pcm.isEmpty else { throw VoiceError.badAudio }
                    c.yield(pcm)
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }

    /// The first request loads the model (~4 s); do it before the user needs it.
    public func warmUp() async {
        _ = try? await voiceSession.data(for: request("Ready."))
    }

    /// Returns the samples of the WAV's "data" chunk.
    public static func pcm(fromWAV d: Data) -> Data? {
        let d = Data(d)
        guard d.count > 12, d.prefix(4) == Data("RIFF".utf8) else { return nil }
        var i = 12
        while i + 8 <= d.count {
            let id = String(decoding: d[i..<i + 4], as: UTF8.self)
            let size = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" { return Data(d[(i + 8)..<min(d.count, i + 8 + size)]) }
            i += 8 + size + (size & 1)
        }
        return nil
    }
}

/// Starts the local Kokoro server if it is installed and not already running, and stops it
/// when Freefall quits.
@MainActor
public final class KokoroServer {
    public static let shared = KokoroServer()
    public static var home: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Freefall/kokoro")
    }
    private var process: Process?

    public var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: Self.home.appendingPathComponent(".venv/bin/python").path)
    }

    public func startIfInstalled() async {
        guard isInstalled, process == nil else { return }
        if await isRunning() { await KokoroVoice().warmUp(); return }
        let p = Process()
        p.executableURL = Self.home.appendingPathComponent(".venv/bin/python")
        p.arguments = ["-m", "mlx_audio.server", "--host", "127.0.0.1", "--port", "\(KokoroVoice.port)",
                       "--log-dir", Self.home.appendingPathComponent("logs").path]
        p.currentDirectoryURL = Self.home
        let log = Self.home.appendingPathComponent("server.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: log) { p.standardOutput = h; p.standardError = h }
        do { try p.run(); process = p } catch { Log.voiceError("Couldn't start Kokoro: \(error.localizedDescription)"); return }
        for _ in 0..<60 {
            if await isRunning() { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        await KokoroVoice().warmUp()
        Log.voiceInfo("Kokoro ready")
    }

    public func stop() { process?.terminate(); process = nil }

    public func isRunning() async -> Bool {
        let req = URLRequest(url: URL(string: "http://127.0.0.1:\(KokoroVoice.port)/v1/models")!, timeoutInterval: 0.5)
        return ((try? await voiceSession.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
    }
}

// MARK: - ElevenLabs (cloud)

/// ElevenLabs Flash v2.5, streamed as 24 kHz PCM. Only the reply text is sent, never the screen.
public struct ElevenLabsVoice: VoiceProvider {
    public static let defaultVoiceID = "onwK4e9ZLuTAKqWW03F9"   // Daniel, a pre-made voice every plan can use
    public let name = "ElevenLabs"
    /// Quota and key errors don't fix themselves in seconds.
    public let cooldown: TimeInterval = 600
    let apiKey: String
    let voiceID: String

    public init(apiKey: String, voiceID: String = ElevenLabsVoice.defaultVoiceID) {
        self.apiKey = apiKey
        self.voiceID = voiceID.isEmpty ? Self.defaultVoiceID : voiceID
    }

    public func synthesize(_ text: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { c in
            let t = Task {
                do {
                    var url = URLComponents(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceID)/stream")!
                    url.queryItems = [URLQueryItem(name: "output_format", value: "pcm_24000")]
                    var req = URLRequest(url: url.url!)
                    req.httpMethod = "POST"
                    req.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
                    req.setValue("application/json", forHTTPHeaderField: "content-type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "text": text, "model_id": "eleven_flash_v2_5",
                        "voice_settings": ["stability": 0.45, "similarity_boost": 0.8],
                    ])
                    let (bytes, resp) = try await voiceSession.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var raw = Data()
                        for try await b in bytes { raw.append(b); if raw.count > 600 { break } }
                        throw VoiceError.http(status, String(decoding: raw, as: UTF8.self))
                    }
                    // ~100 ms of audio per chunk.
                    var pending = Data()
                    for try await b in bytes {
                        pending.append(b)
                        if pending.count >= 4800 { c.yield(pending); pending = Data() }
                    }
                    if !pending.isEmpty { c.yield(pending) }
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }

    public func warmUp() async {
        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/models")!)
        req.httpMethod = "HEAD"
        _ = try? await voiceSession.data(for: req)
    }
}
