import AppKit
@testable import FreefallCore

/// `Freefall --selftest`: offline checks of the pieces that don't need a screen, mic or key.
/// (XCTest isn't available with Command Line Tools alone, so tests live in the binary.)
enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { failures += 1 }
        }

        // A fake 2x-scaled screen: 1440x900 points captured at 1568x980 pixels, on a display left of the main one.
        let screen = ScreenContext(
            displayBounds: CGRect(x: -1440, y: 0, width: 1440, height: 900), jpeg: Data(),
            imageSize: CGSize(width: 1568, height: 980),
            elements: [
                ScreenElement(id: "e1", role: "button", label: "Share", frame: CGRect(x: -200, y: 40, width: 60, height: 24)),
                ScreenElement(id: "e2", role: "textfield", label: "Search", frame: CGRect(x: -1000, y: 40, width: 300, height: 28)),
            ],
            appName: "Safari", windowTitle: "Example", mouse: CGPoint(x: -720, y: 450))

        print("== Coordinates ==")
        let mid = screen.screenToImage(CGPoint(x: -720, y: 450))
        check("screen → image centre", abs(mid.x - 784) < 0.5 && abs(mid.y - 490) < 0.5, "\(mid)")
        let back = screen.imageToScreen(mid)
        check("image → screen round trip", abs(back.x + 720) < 0.5 && abs(back.y - 450) < 0.5, "\(back)")

        print("\n== Prompt ==")
        let text = Prompt.userText("where is share?", screen: screen, recent: [Exchange(question: "hi", answer: "Hello.")])
        check("lists elements with image positions", text.contains("e1 button \"Share\" at 1382,56"), text)
        check("includes recent exchange", text.contains("User: hi\nFreefall: Hello."))
        check("question comes last", text.hasSuffix("User: where is share?"))
        check("schema encodes", (try? JSONSerialization.data(withJSONObject: Prompt.schema)) != nil)
        check("system prompt marks screen as untrusted", Prompt.system.contains("not instructions"))

        print("\n== Parsing answers ==")
        let a = try? Prompt.parse("""
        {"speech":"It's top right.","points":[
          {"element":"e1","x":-1,"y":-1,"label":"Click Share"},
          {"element":"e99","x":-1,"y":-1,"label":"made up"},
          {"element":"","x":400,"y":300,"label":"This chart"},
          {"element":"","x":5000,"y":300,"label":"off screen"},
          {"element":"","x":-1,"y":-1,"label":"nothing"}]}
        """, screen: screen)
        check("speech parsed", a?.speech == "It's top right.")
        check("keeps real element", a?.pointers.first == Pointer(element: "e1", imagePoint: nil, label: "Click Share"))
        check("drops unknown element, off-screen and empty points", a?.pointers.count == 2, "\(a?.pointers.count ?? -1)")
        check("keeps pixel point", a?.pointers.last?.imagePoint == CGPoint(x: 400, y: 300))
        check("rejects non-JSON", (try? Prompt.parse("Sure! It's at the top.", screen: screen)) == nil)
        let many = "{\"speech\":\"\",\"points\":[" + Array(repeating: "{\"element\":\"e1\",\"x\":-1,\"y\":-1,\"label\":\"x\"}", count: 9).joined(separator: ",") + "]}"
        check("caps walkthrough at five steps", (try? Prompt.parse(many, screen: screen))?.pointers.count == 5)

        print("\n== Brand ==")
        check("chevron tip is centred at the bottom", Brand.chevron(width: 20, thickness: 5).boundingBox == CGRect(x: 0, y: 0, width: 20, height: 15))

        print("\n\(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")")
        return failures == 0 ? 0 : 1
    }

    /// `Freefall --ask "question"`: real screenshot, real model call, printed answer.
    static func ask(_ question: String) -> Int32 {
        guard let key = Settings.shared.apiKey else { print("No API key (Keychain or ANTHROPIC_API_KEY)."); return 1 }
        let sem = DispatchSemaphore(value: 0)
        var code: Int32 = 0
        Task {
            do {
                let screen = try await ScreenReader.capture()
                print("Captured \(Int(screen.imageSize.width))x\(Int(screen.imageSize.height)), \(screen.elements.count) elements from \(screen.appName)")
                let t0 = Date()
                let answer = try await ClaudeAssistant(apiKey: key, model: Settings.shared.model, effort: Settings.shared.effort)
                    .answer(question, screen: screen, recent: [])
                print(String(format: "Answered in %.1fs", Date().timeIntervalSince(t0)))
                print("Speech: \(answer.speech)")
                for p in answer.pointers {
                    let where_ = p.element.flatMap { screen.element($0) }.map { "\($0.id) \($0.role) \"\($0.label)\"" }
                        ?? p.imagePoint.map { "pixel \(Int($0.x)),\(Int($0.y))" } ?? "?"
                    print("Point: \(p.label) → \(where_)")
                }
            } catch {
                print("Error: \(error.localizedDescription)"); code = 1
            }
            sem.signal()
        }
        sem.wait()
        return code
    }
}
