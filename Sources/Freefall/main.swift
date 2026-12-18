import AppKit

if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run())
}
if let i = CommandLine.arguments.firstIndex(of: "--ask"), i + 1 < CommandLine.arguments.count {
    // Headless: one screenshot, one question, answer printed. Handy for trying prompts.
    exit(SelfTest.ask(CommandLine.arguments[i + 1]))
}

MainActor.assumeIsolated {
    if let i = CommandLine.arguments.firstIndex(of: "--local-agent-test"), i + 1 < CommandLine.arguments.count {
    exit(SelfTest.localAgentTest(imagePath: CommandLine.arguments[i + 1]))
}
if let i = CommandLine.arguments.firstIndex(of: "--local-test"), i + 1 < CommandLine.arguments.count {
    // Runs one question through the local model against an image file, with a few fake elements.
    exit(SelfTest.localTest(imagePath: CommandLine.arguments[i + 1]))
}

let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
