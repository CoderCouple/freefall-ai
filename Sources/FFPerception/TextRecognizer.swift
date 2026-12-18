import CoreGraphics
import Foundation
import Vision
import FFKit

/// On-device text recognition for apps that don't describe themselves to Accessibility
/// (games, some Electron and Java apps, remote desktops, images). Each line of text becomes an
/// element the model can point at or click, with ids t1, t2… so they never clash with AX ids.
public enum TextRecognizer {
    /// Fewer useful AX elements than this in the app's windows means the tree is too thin to rely on.
    public static let thinTree = 8

    /// Recognises text lines in `image`, which shows `bounds` (global, top-left origin).
    public static func elements(in image: CGImage, bounds: CGRect, limit: Int = 150) -> [ScreenElement] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast            // ~100 ms on Apple silicon; accurate is ~5x slower
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: image)
        guard (try? handler.perform([request])) != nil else { return [] }
        var out: [ScreenElement] = []
        for obs in request.results ?? [] {
            guard out.count < limit, let text = obs.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces),
                  text.count >= 2, obs.confidence > 0.3 else { continue }
            // Vision boxes are normalised with a bottom-left origin.
            let b = obs.boundingBox
            let frame = CGRect(x: bounds.minX + b.minX * bounds.width, y: bounds.minY + (1 - b.maxY) * bounds.height,
                               width: b.width * bounds.width, height: b.height * bounds.height)
            out.append(ScreenElement(id: "t\(out.count + 1)", role: "text", label: text.count > 80 ? String(text.prefix(80)) + "…" : text, frame: frame))
        }
        return out
    }
}
