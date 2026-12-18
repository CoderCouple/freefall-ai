# Octopod AI

**See. Understand. Act.** One companion. Every application. Any compatible model.

Octopod AI (formerly Freefall) is an open-source AI companion for macOS. Hold a key, ask about anything on your screen, and the octopus flies to the answer and tells you what to do.

> Status: **v0.1 in development.** Not ready for daily use yet.

## Modes

| Mode | What it does | Status |
|---|---|---|
| **Guide** | Points at things on screen, draws annotations, walks you through steps | v0.1 (pointing), v0.2 (drawing) |
| **Live** | Real-time voice conversation about what you're looking at | v0.1 (push-to-talk) |
| **Agent** | Does the clicking for you, with approvals and verification | v0.3 |

## Use (v0.1)

- **Hold right ⌥** and speak. Release to ask.
- **Tap right ⌥** to type instead.
- **Esc** stops speaking and clears the pointer.

Octopod only looks at your screen when you ask. Each question sends one screenshot of the display under your mouse to the model you chose. Speech is recognised on your Mac. Your API key is stored in the macOS Keychain. There is no Octopod server.

## Build

Requires macOS 14+ and Swift 5.10+ (Command Line Tools are enough).

```bash
swift build
.build/debug/Freefall --selftest          # offline checks, no key needed
ANTHROPIC_API_KEY=… .build/debug/Freefall --ask "what am I looking at?"
```

A signed `.app` bundle script is coming; until then microphone and speech permissions need the app bundle.

## Roadmap

v0.1 companion cursor, voice, screen awareness, pointing · v0.2 drawing and walkthroughs · v0.3 computer control with verification · v0.4 local models (Ollama, MLX), any provider, MCP · v0.5 skills and overlays · v0.6 background agents, memory, phone control · v1.0 Windows and Linux.

## License

MIT. See [LICENSE](LICENSE).
