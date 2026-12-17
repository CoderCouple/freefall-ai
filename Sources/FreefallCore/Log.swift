import Foundation
import os

/// Stage timings, visible in Console.app (subsystem ai.freefall) and Instruments.
public enum Log {
    static let logger = Logger(subsystem: "ai.freefall", category: "timing")

    public static func timing(_ stage: String, since start: Date) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        logger.info("\(stage, privacy: .public): \(ms) ms")
    }
}
