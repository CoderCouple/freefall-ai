import AppKit
import SwiftUI

/// The Octonote octopus as Freefall's mascot. Body and faces are the same geometry as
/// octonote-ai `packages/shared/src/octopus.ts` (512 × 512 viewBox): body in `ink`, face cut
/// out in `paper`. Freefall uses periwinkle ink on an obsidian face.
enum Octopus {
    enum Mood { case happy, waiting, error, sleepy }

    static let body = SVGPath.parse("M440.86,303.607c-27.106,0-59.31-6.311-68.409-24.022c-5.41-10.534,0.128-22.059,5.728-29.872c21.037-29.36,32.158-62.108,32.158-94.703C410.336,69.538,341.101,0,255.999,0S101.662,69.538,101.662,155.01c0,32.595,11.12,65.343,32.158,94.703c5.598,7.813,11.138,19.339,5.728,29.872c-9.099,17.712-41.303,24.022-68.409,24.022c-30.01,0-54.424,24.497-54.424,54.609s24.415,54.609,54.424,54.609c13.878,0,32.714-3.057,49.694-7.208c-3.563,2.705-7.187,5.417-10.638,7.91c-21.305,15.39-28.094,40.131-17.718,64.568c6.132,14.441,18.071,25.704,32.76,30.902c13.514,4.781,27.708,3.827,39.96-2.695c35.939-19.129,59.199-51.213,76.181-74.639c4.617-6.369,10.521-14.513,14.62-19.001c4.099,4.489,10.003,12.633,14.621,19.001c16.983,23.426,40.242,55.509,76.181,74.639c7.114,3.786,14.882,5.698,22.793,5.698c5.713,0,11.5-0.997,17.168-3.002c14.688-5.197,26.629-16.46,32.76-30.902c10.375-24.438,3.587-49.178-17.717-64.568c-3.453-2.493-7.075-5.206-10.639-7.91c16.979,4.15,35.818,7.208,49.694,7.208c30.01,0,54.424-24.497,54.424-54.609C495.285,328.106,470.87,303.607,440.86,303.607z")

    enum Part {
        case rect(CGRect, r: CGFloat)
        case dot(CGPoint, r: CGFloat, pulse: Int)
        case stroke(CGPath, width: CGFloat)
    }

    static let faces: [Mood: [Part]] = [
        .happy: [.rect(CGRect(x: 187, y: 146, width: 34, height: 54), r: 17),
                 .rect(CGRect(x: 291, y: 146, width: 34, height: 54), r: 17),
                 .stroke(SVGPath.parse("M234 230 Q256 248 278 230"), width: 15)],
        .waiting: [.rect(CGRect(x: 199, y: 140, width: 32, height: 48), r: 16),
                   .rect(CGRect(x: 303, y: 140, width: 32, height: 48), r: 16),
                   .dot(CGPoint(x: 234, y: 238), r: 10, pulse: 0),
                   .dot(CGPoint(x: 256, y: 238), r: 10, pulse: 1),
                   .dot(CGPoint(x: 278, y: 238), r: 10, pulse: 2)],
        .error: [.stroke(SVGPath.parse("M187 156 L221 190"), width: 15), .stroke(SVGPath.parse("M221 156 L187 190"), width: 15),
                 .stroke(SVGPath.parse("M291 156 L325 190"), width: 15), .stroke(SVGPath.parse("M325 156 L291 190"), width: 15),
                 .stroke(SVGPath.parse("M224 242 Q235 232 246 242 Q257 252 268 242 Q278 234 288 242"), width: 14)],
        .sleepy: [.stroke(SVGPath.parse("M186 172 Q204 190 222 172"), width: 15),
                  .stroke(SVGPath.parse("M290 172 Q308 190 326 172"), width: 15),
                  .stroke(SVGPath.parse("M242 234 Q256 242 270 234"), width: 15)],
    ]
}

/// Draws the octopus at any size. `blink` closes the eyes (0 = open, 1 = shut); `talk`
/// opens the mouth (0 = smile, 1 = open) for speaking; `time` drives the waiting dots.
struct OctopusView: View {
    var mood: Octopus.Mood
    var ink: Color
    var paper: Color
    var blink: CGFloat = 0
    var talk: CGFloat = 0
    var time: Double = 0
    /// Where it's looking, each axis -1…1 (screen directions, y down). Eyes move most, mouth a little.
    var gaze: CGVector = .zero

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 512
            ctx.translateBy(x: (size.width - 512 * s) / 2, y: (size.height - 512 * s) / 2)
            ctx.scaleBy(x: s, y: s)
            ctx.fill(Path(Octopus.body), with: .color(ink))
            let eyeShift = CGAffineTransform(translationX: gaze.dx * 22, y: gaze.dy * 16)
            let mouthShift = CGAffineTransform(translationX: gaze.dx * 8, y: gaze.dy * 5)
            for part in Octopus.faces[mood] ?? [] {
                switch part {
                case .rect(let r0, let rad):
                    let r = r0.applying(eyeShift)
                    // Blink squashes the capsule eyes toward their centre line.
                    let h = max(8, r.height * (1 - blink))
                    let eye = CGRect(x: r.minX, y: r.midY - h / 2, width: r.width, height: h)
                    ctx.fill(Path(roundedRect: eye, cornerRadius: min(rad, h / 2)), with: .color(paper))
                case .dot(let c0, let r, let pulse):
                    let c = c0.applying(mouthShift)
                    let phase = (time / 1.2 + Double(pulse) * 0.2 / 1.2).truncatingRemainder(dividingBy: 1)
                    let alpha = 0.2 + 0.8 * abs(cos(phase * .pi))
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(paper.opacity(alpha)))
                case .stroke(let p0, let w):
                    let isMouth = p0.boundingBox.minY > 200
                    var t = isMouth ? mouthShift : eyeShift
                    let p = p0.copy(using: &t) ?? p0
                    if mood == .happy, talk > 0.05, isMouth {
                        // Speaking: the smile opens into a rounded mouth.
                        let open = CGRect(x: 236, y: 226, width: 40, height: 8 + 26 * talk).applying(mouthShift)
                        ctx.fill(Path(roundedRect: open, cornerRadius: 12), with: .color(paper))
                    } else {
                        ctx.stroke(Path(p), with: .color(paper), style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round))
                    }
                }
            }
        }
    }
}

/// Minimal SVG path parser: M L H V C S Q T Z in absolute and relative forms — enough for
/// the octopus and its faces.
enum SVGPath {
    static func parse(_ d: String) -> CGPath {
        let p = CGMutablePath()
        var tokens = tokenize(d)[...]
        var cur = CGPoint.zero, start = CGPoint.zero
        var lastCtrl: CGPoint?
        var cmd: Character = "M"

        func num() -> CGFloat {
            if case .number(let n)? = tokens.first { tokens.removeFirst(); return n }
            return 0
        }
        func hasNumber() -> Bool { if case .number? = tokens.first { return true }; return false }

        while !tokens.isEmpty {
            if case .command(let c)? = tokens.first { cmd = c; tokens.removeFirst() }
            let rel = cmd.isLowercase
            func pt() -> CGPoint {
                let x = num(), y = num()
                return rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
            }
            switch cmd.uppercased().first! {
            case "M":
                cur = pt(); start = cur; p.move(to: cur); lastCtrl = nil
                cmd = rel ? "l" : "L"                       // implicit lineto after the first pair
            case "L": cur = pt(); p.addLine(to: cur); lastCtrl = nil
            case "H": let x = num(); cur.x = rel ? cur.x + x : x; p.addLine(to: cur); lastCtrl = nil
            case "V": let y = num(); cur.y = rel ? cur.y + y : y; p.addLine(to: cur); lastCtrl = nil
            case "C":
                let c1 = pt(), c2 = pt(), e = pt()
                p.addCurve(to: e, control1: c1, control2: c2); lastCtrl = c2; cur = e
            case "S":
                let c1 = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let c2 = pt(), e = pt()
                p.addCurve(to: e, control1: c1, control2: c2); lastCtrl = c2; cur = e
            case "Q":
                let c = pt(), e = pt()
                p.addQuadCurve(to: e, control: c); lastCtrl = c; cur = e
            case "T":
                let c = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let e = pt(); p.addQuadCurve(to: e, control: c); lastCtrl = c; cur = e
            case "Z":
                p.closeSubpath(); cur = start; lastCtrl = nil
                if !hasNumber() { continue }
            default:
                tokens.removeFirst()
            }
        }
        return p
    }

    private enum Token { case command(Character), number(CGFloat) }

    private static func tokenize(_ d: String) -> [Token] {
        var out: [Token] = []
        var numBuf = ""
        func flush() { if let v = Double(numBuf) { out.append(.number(CGFloat(v))) }; numBuf = "" }
        for ch in d {
            if "MmLlHhVvCcSsQqTtZz".contains(ch) { flush(); out.append(.command(ch)) }
            else if ch == "-" { if !numBuf.isEmpty && !numBuf.hasSuffix("e") { flush() }; numBuf.append(ch) }
            else if ch == "." { if numBuf.contains(".") { flush() }; numBuf.append(ch) }
            else if ch.isNumber || ch == "e" { numBuf.append(ch) }
            else { flush() }   // comma or space
        }
        flush()
        return out
    }
}
