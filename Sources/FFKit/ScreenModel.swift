import CoreGraphics
import Foundation

/// One thing on screen the model can point at, read from the accessibility tree.
public struct ScreenElement: Sendable {
    public let id: String
    public let role: String
    public let label: String
    /// Global display coordinates (top-left origin), the space AX and CGEvent use.
    public let frame: CGRect
    /// A password field: the agent must never type into it.
    public var secure = false

    public init(id: String, role: String, label: String, frame: CGRect, secure: Bool = false) {
        self.id = id; self.role = role; self.label = label; self.frame = frame; self.secure = secure
    }
}

/// What Freefall sees at the moment the user asks: one screenshot of the display under the
/// mouse, plus the labelled elements of the app in front. Elements let the model point
/// precisely; the screenshot covers everything AX can't describe (canvases, video, games).
public struct ScreenContext: Sendable {
    public let displayBounds: CGRect
    public let jpeg: Data
    public let imageSize: CGSize
    public let elements: [ScreenElement]
    public let appName: String
    public let windowTitle: String
    public let mouse: CGPoint

    public init(displayBounds: CGRect, jpeg: Data, imageSize: CGSize, elements: [ScreenElement],
                appName: String, windowTitle: String, mouse: CGPoint) {
        self.displayBounds = displayBounds; self.jpeg = jpeg; self.imageSize = imageSize; self.elements = elements
        self.appName = appName; self.windowTitle = windowTitle; self.mouse = mouse
    }

    public func imageToScreen(_ p: CGPoint) -> CGPoint {
        CGPoint(x: displayBounds.minX + p.x / imageSize.width * displayBounds.width,
                y: displayBounds.minY + p.y / imageSize.height * displayBounds.height)
    }

    public func screenToImage(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - displayBounds.minX) / displayBounds.width * imageSize.width,
                y: (p.y - displayBounds.minY) / displayBounds.height * imageSize.height)
    }

    public func element(_ id: String) -> ScreenElement? { elements.first { $0.id == id } }

    /// Compact list for the prompt, positions in screenshot pixels so the model can match them to the image.
    public var elementsText: String {
        elements.map { e in
            let c = screenToImage(CGPoint(x: e.frame.midX, y: e.frame.midY))
            return "\(e.id) \(e.role) \"\(e.label)\" at \(Int(c.x)),\(Int(c.y))"
        }.joined(separator: "\n")
    }
}
