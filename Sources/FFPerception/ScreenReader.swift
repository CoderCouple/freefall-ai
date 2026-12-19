import AppKit
import ApplicationServices
import ScreenCaptureKit
import FFKit

/// Live AX handles for the elements of the most recent snapshot, by id, so the agent can press
/// a button through Accessibility rather than by clicking coordinates.
public enum ElementHandles {
    nonisolated(unsafe) private static var map: [String: AXUIElement] = [:]
    private static let lock = NSLock()
    static func replace(_ m: [String: AXUIElement]) { lock.withLock { map = m } }
    public static func handle(_ id: String) -> AXUIElement? { lock.withLock { map[id] } }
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

    /// One frame for the phone's live view: the display under the mouse, Octopod's own overlays
    /// included (so the octopus is visible guiding), smaller and lighter than a model screenshot,
    /// and without the accessibility read.
    public static func frame(maxEdge: CGFloat = 1280, quality: CGFloat = 0.55) async throws -> Data {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(mouseLocation(), 1, &id, &count)
        if count == 0 { id = CGMainDisplayID() }
        let bounds = CGDisplayBounds(id)
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { throw Failure.captureFailed(error.localizedDescription) }
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw Failure.noDisplay }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scale = min(CGFloat(filter.pointPixelScale), maxEdge / max(bounds.width, bounds.height))
        let config = SCStreamConfiguration()
        config.width = Int(bounds.width * scale)
        config.height = Int(bounds.height * scale)
        config.showsCursor = true
        let cg: CGImage
        do { cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
        catch { throw Failure.captureFailed(error.localizedDescription) }
        guard let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: quality])
        else { throw Failure.captureFailed("could not encode image") }
        return jpeg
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
        var (elements, title) = front.map { readElements(pid: $0.processIdentifier, within: bounds) } ?? ([], "")
        // A thin accessibility tree (menu bar aside) means the app draws its own UI: read the text off the pixels.
        if elements.filter({ $0.role != "menubaritem" }).count < TextRecognizer.thinTree {
            elements += TextRecognizer.elements(in: cg, bounds: bounds)
        }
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
        // Text fields show what's in them too ("Address and search bar" = "youtube.com"), so the
        // agent can read a browser's address or check what it typed. Never for password fields.
        let editable = ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"].contains(role)
            && (attr(el, kAXSubroleAttribute) as String?) != "AXSecureTextField"
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let s: String = attr(el, a), let t = clean(s) {
                if editable, let v: String = attr(el, kAXValueAttribute), let value = clean(v), value != t { return "\(t)\" = \"\(value)" }
                return t
            }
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
