import Foundation

/// Where to put the front window. Instant and reversible, so it never needs approval.
public enum WindowPlace: String, CaseIterable, Sendable {
    case left, right, top, bottom, topLeft = "top_left", topRight = "top_right", bottomLeft = "bottom_left",
         bottomRight = "bottom_right", maximize, center, minimize

    /// "move this window to the top left" → .topLeft
    public static func parse(_ s: String) -> WindowPlace? {
        let t = s.lowercased().replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        let corners: [(String, WindowPlace)] = [("top left", .topLeft), ("upper left", .topLeft), ("top right", .topRight),
                                                ("upper right", .topRight), ("bottom left", .bottomLeft), ("lower left", .bottomLeft),
                                                ("bottom right", .bottomRight), ("lower right", .bottomRight)]
        if let c = corners.first(where: { t.contains($0.0) }) { return c.1 }
        if t.contains("maxim") || t.contains("full") || t.contains("bigger") { return .maximize }
        if t.contains("minim") || t.contains("hide") { return .minimize }
        if t.contains("cent") || t.contains("middle") { return .center }
        for p in [WindowPlace.left, .right, .top, .bottom] where t.range(of: "\\b\(p.rawValue)\\b", options: .regularExpression) != nil { return p }
        return nil
    }
}

public enum VolumeChange: Equatable, Sendable {
    case up, down, mute, unmute, set(Int)

    public var summary: String {
        switch self {
        case .up: return "Turn the volume up"
        case .down: return "Turn the volume down"
        case .mute: return "Mute"
        case .unmute: return "Unmute"
        case .set(let n): return "Set the volume to \(n)%"
        }
    }

    public static func parse(_ s: String) -> VolumeChange? {
        let t = s.lowercased()
        if t.contains("unmute") || t.contains("un-mute") || t.contains("sound on") { return .unmute }
        if t.contains("mute") || t.contains("sound off") || t.contains("silence") { return .mute }
        if let r = t.range(of: "\\d{1,3}", options: .regularExpression), let n = Int(t[r]) { return .set(min(100, n)) }
        if t.contains("up") || t.contains("louder") || t.contains("increase") || t.contains("raise") { return .up }
        if t.contains("down") || t.contains("quieter") || t.contains("lower") || t.contains("decrease") || t.contains("softer") { return .down }
        return nil
    }
}
