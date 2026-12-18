import AppKit
import ApplicationServices
import ScreenCaptureKit

/// One thing on screen the model can point at, read from the accessibility tree.
public struct ScreenElement: Sendable {
    public let id: String
    public let role: String
    public let label: String
    /// Global display coordinates (top-left origin), the space AX and CGEvent use.
    public let frame: CGRect
    /// A password field: the agent must never type into it.
    public var secure = false
}

/// Live AX handles for the elements of the most recent snapshot, by id, so the agent can press
/// a button through Accessibility rather than by clicking coordinates.
public enum ElementHandles {
    nonisolated(unsafe) private static var map: [String: AXUIElement] = [:]
    private static let lock = NSLock()
    static func replace(_ m: [String: AXUIElement]) { lock.withLock { map = m } }
    public static func handle(_ id: String) -> AXUIElement? { lock.withLock { map[id] } }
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

public enum ScreenReader {
    public enum Failure: LocalizedError {
        case noDisplay, captureFailed(String)
        public var errorDescription: String? {
            switch self {
            case .noDisplay: return "Couldn't find the display under the mouse."
            case .captureFailed(let m): return "Screen capture failed: \(m). Check Screen Recording permission."
            }
        }
    }

    /// Longest image edge sent to the model. Larger costs more and answers slower.
    static let maxEdge: CGFloat = 1568

    /// Global mouse position in top-left-origin coordinates.
    public static func mouseLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    public static func capture() async throws -> ScreenContext {
        let mouse = mouseLocation()
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(mouse, 1, &id, &count)
        if count == 0 { id = CGMainDisplayID() }
        let bounds = CGDisplayBounds(id)

        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { throw Failure.captureFailed(error.localizedDescription) }
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw Failure.noDisplay }
        // Leave Freefall's own cursor and bubble out of the picture.
        let mine = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        // Retina pixels, capped so the long edge stays within maxEdge.
        let scale = min(CGFloat(filter.pointPixelScale), maxEdge / max(bounds.width, bounds.height))
        let config = SCStreamConfiguration()
        config.width = Int(bounds.width * scale)
        config.height = Int(bounds.height * scale)
        config.showsCursor = true
        let cg: CGImage
        do { cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
        catch { throw Failure.captureFailed(error.localizedDescription) }
        guard let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.75])
        else { throw Failure.captureFailed("could not encode image") }

        let front = NSWorkspace.shared.frontmostApplication
        let (elements, title) = front.map { readElements(pid: $0.processIdentifier, within: bounds) } ?? ([], "")
        return ScreenContext(displayBounds: bounds, jpeg: jpeg, imageSize: CGSize(width: cg.width, height: cg.height),
                             elements: elements, appName: front?.localizedName ?? "", windowTitle: title, mouse: mouse)
    }

    private static let usefulRoles: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXTextField",
        "AXTextArea", "AXSearchField", "AXComboBox", "AXSlider", "AXTab", "AXTabGroup", "AXMenuItem", "AXMenuBarItem",
        "AXDisclosureTriangle", "AXCell", "AXRow", "AXImage", "AXStaticText", "AXHeading", "AXToolbar", "AXSwitch",
        "AXIncrementor", "AXColorWell", "AXSegmentedControl",
    ]

    /// Walks the front app's windows breadth-first and keeps labelled, visible elements.
    public static func readElements(pid: pid_t, within bounds: CGRect, limit: Int = 300) -> ([ScreenElement], String) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)   // a hung app must not hang the answer
        var roots: [AXUIElement] = []
        if let w: AXUIElement = attr(app, kAXFocusedWindowAttribute) { roots.append(w) }
        for w in (attr(app, kAXWindowsAttribute) as [AXUIElement]?) ?? [] where !roots.contains(where: { CFEqual($0, w) }) {
            roots.append(w)
        }
        if let bar: AXUIElement = attr(app, kAXMenuBarAttribute) { roots.append(bar) }
        let title: String = roots.first.flatMap { attr($0, kAXTitleAttribute) } ?? ""

        var out: [ScreenElement] = []
        var handles: [String: AXUIElement] = [:]
        var seen = Set<String>()
        var queue = roots.map { ($0, 0) }
        var visited = 0
        while !queue.isEmpty, out.count < limit, visited < 4000 {
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role: String = attr(el, kAXRoleAttribute) ?? ""
            if let frame = frame(of: el), frame.width > 2, frame.height > 2, bounds.intersects(frame),
               usefulRoles.contains(role), let label = label(of: el, role: role) {
                // Lists repeat the same label many times; one is enough to point at.
                let key = "\(role)|\(label)|\(Int(frame.midX / 8))|\(Int(frame.midY / 8))"
                if seen.insert(key).inserted {
                    let id = "e\(out.count + 1)"
                    let subrole: String = attr(el, kAXSubroleAttribute) ?? ""
                    var e = ScreenElement(id: id, role: role.dropFirst(2).lowercased(), label: label, frame: frame)
                    e.secure = subrole == "AXSecureTextField"
                    out.append(e)
                    handles[id] = el
                }
            }
            if depth < 40, let kids: [AXUIElement] = attr(el, kAXChildrenAttribute) {
                queue.append(contentsOf: kids.map { ($0, depth + 1) })
            }
        }
        ElementHandles.replace(handles)
        return (out, title)
    }

    private static func label(of el: AXUIElement, role: String) -> String? {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let s: String = attr(el, a), let t = clean(s) { return t }
        }
        if ["AXStaticText", "AXHeading", "AXTextField", "AXSearchField", "AXCell"].contains(role),
           let s: String = attr(el, kAXValueAttribute), let t = clean(s) { return t }
        if let s: String = attr(el, kAXPlaceholderValueAttribute), let t = clean(s) { return t }
        return nil
    }

    private static func clean(_ s: String) -> String? {
        let t = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        return t.count > 80 ? String(t.prefix(80)) + "…" : t
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        guard let pv: AXValue = attr(el, kAXPositionAttribute), let sv: AXValue = attr(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv, .cgPoint, &p)
        AXValueGetValue(sv, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }
}
