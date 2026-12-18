import Foundation
import os

/// Stage timings, visible in Console.app (subsystem ai.freefall) and Instruments.
public enum Log {
    static let logger = Logger(subsystem: "ai.freefall", category: "timing")

    static let voiceLog = Logger(subsystem: "ai.freefall", category: "voice")

    /// Errors are logged at .error so they persist and show up in `log show`.
    public static func voiceError(_ message: String) {
        voiceLog.error("\(message, privacy: .public)")
    }

    public static func voiceInfo(_ message: String) {
        voiceLog.notice("\(message, privacy: .public)")
    }

    public static func timing(_ stage: String, since start: Date) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        logger.notice("\(stage, privacy: .public): \(ms) ms")
    }
}
