# Octopod AI architecture

Status: proposed, December 2026. Clicky = `farzaa/clicky` (MIT). Based on reading three codebases: **Glide** (Swift, voice computer-use agent), **Clicky** (Swift, voice + pointing companion) and **Hermes Agent** (Python, memory/skills/scheduling), plus our own v0.1. Nothing is copied wholesale; where an idea came from one of them it says so.

## 1. Principles, in priority order

1. **Fast.** Release the key → the cursor is moving in under 1.5 s and the first word is spoken in under 1.2 s. Every stage has a budget and is measured (section 4).
2. **Safe by construction.** Safety is a mandatory pipeline every action passes through, classified by what the action *does*, never a setting that can be turned off and never only a word list.
3. **Interruptible.** Every piece of work belongs to a cancellable task tree. One Esc, a new key press, or the user moving the mouse cancels everything below it, including queued work.
4. **Private.** Looks only when asked; one screenshot per question; nothing stored by default; secrets in the Keychain; logs redacted.
5. **One core, three modes.** Guide, Live and Agent are thin layers over the same perception, model, voice and safety services, so switching modes keeps the conversation.
6. **Testable without a screen.** Every OS touchpoint sits behind a protocol so the core can be unit-tested and replayed from recorded fixtures.

## 2. The shape

```mermaid
flowchart TB
  subgraph Surfaces["Surfaces (AppKit/SwiftUI)"]
    Island[Notch island]
    Cursor[Companion cursor + annotations]
    Bar[Command bar ⌥Space]
    Menu[Menu bar]
    Panels[Live panel · Agent panel · Settings · Workspace]
  end

  subgraph Modes
    Guide[Guide: point, draw, walk through]
    Live[Live: voice conversation]
    Agent[Agent: plan, act, verify]
  end

  subgraph Core["FreefallCore"]
    Session[Session + Turn orchestrator]
    Bus[(Event bus: AsyncStream)]
    Perception[Perception: capture, AX, OCR marks]
    Models[Model router + providers]
    Voice[Voice: STT, TTS, VAD]
    Policy[Policy pipeline + approvals]
    Exec[Executor: typed actions]
    Verify[Verifier: before/after probes]
    Memory[Memory + session search]
    Skills[Skills]
    MCP[MCP client]
  end

  subgraph Platform["Platform adapters (protocols)"]
    AX[Accessibility]
    SCK[ScreenCaptureKit]
    Input[CGEvent input]
    Audio[AVAudioEngine]
    KC[Keychain]
    DB[(SQLite + FTS5)]
  end

  Surfaces --> Modes --> Session
  Session <--> Bus
  Session --> Perception & Models & Voice & Policy & Memory & Skills & MCP
  Policy --> Exec --> Verify
  Perception --> AX & SCK
  Exec --> Input & AX
  Voice --> Audio
  Models --> KC
  Memory --> DB
```

Surfaces never call services directly: they send intents to the session and render events from the bus. This is the main correction to both Swift codebases, where one large object (`AgentSession`, `CompanionManager`) owns UI state, networking, execution and safety together.

## 3. Modules (Swift package targets)

| Target | Responsibility | Depends on |
|---|---|---|
| `FFKit` | Value types shared by everything: `Action`, `Pointer`, `Observation`, `Turn`, `Event`, `Risk`, errors. No AppKit. | — |
| `FFPlatform` | Protocols + live implementations: `AccessibilityReading`, `ScreenCapturing`, `InputDriving`, `AudioIO`, `SecretStore`, `Clock`. Fakes live beside them. | FFKit |
| `FFPerception` | Builds an `Observation`: screenshot of the display under the mouse, AX element list with stable refs (`e12 button "Send" @640,512`), stale-ref re-resolution, thin-tree fallback to OCR marks + grid, menu index, window model. *(Glide's ScreenReader/VisionMarks/MenuIndex ideas; rewritten as an actor with async reads.)* | FFKit, FFPlatform |
| `FFModels` | `ModelProvider` protocol, router, providers: Anthropic (default), OpenAI-compatible (OpenAI, Gemini compat, Ollama, LM Studio, MLX server, custom). Streaming, tool calls, normalized response with an opaque `providerState` field round-tripped untouched *(Hermes's `provider_data`)*. | FFKit |
| `FFVoice` | Push-to-talk capture, on-device STT (Apple Speech) with pluggable cloud STT, sentence-streamed TTS (system voice; ElevenLabs etc. pluggable), VAD + barge-in. Realtime voice providers live here behind `RealtimeVoiceProvider`. | FFKit, FFPlatform |
| `FFPolicy` | The safety pipeline (section 6) and the approval service. | FFKit |
| `FFAgent` | Typed executor, verifier, planner, repeat/blind-click guards, undo journal. | FFKit, FFPlatform, FFPerception, FFPolicy |
| `FFMemory` | SQLite (system `libsqlite3`, no dependency) with FTS5 transcript search, `MEMORY.md`/`USER.md` curated notes. | FFKit |
| `FFSkills` | `SKILL.md` skills (agentskills.io format), progressive disclosure, recorder. | FFKit, FFMemory |
| `FFMCP` | MCP client: stdio + streamable HTTP, tools exposed as `mcp__server__tool`, per-server trust. | FFKit, FFPolicy |
| `FreefallCore` | `Session`, `TurnRunner`, mode controllers (Guide/Live/Agent), event bus. | all of the above |
| `Freefall` (app) | Surfaces: island, cursor, annotations, command bar, menu, panels, settings, onboarding. Design tokens. | FreefallCore |
| `FreefallTests` (executable) | Unit + replay tests (Command Line Tools have no XCTest, so tests run as a binary, like `--selftest` today). | all |

Rule: only `FFPlatform` and the app target import AppKit/ApplicationServices/ScreenCaptureKit. Everything else is testable on plain values.

## 4. The speed budget

Target: **key release → cursor moving < 1.5 s, first audio < 1.2 s** for a Guide question on a cloud model; faster on a local model.

| Stage | Budget | How |
|---|---|---|
| Perception | **0 ms on the critical path** | Start the screenshot and AX walk on key **press**, in parallel, while the user is still talking. Cache by window; re-use if nothing changed. |
| Transcript final | ≤ 150 ms after release | Streaming on-device recognition is already running; release just finalizes. |
| Connection | 0 ms | Pre-open the HTTPS/2 connection to the provider on key press. |
| Request size | small | 1568-px JPEG at q≈0.7; element list capped at 300 lines; when the AX list is rich and the question is about a named control, send **elements only, no image** (much faster). |
| Prompt | cached | Static system prompt + schema first, cached by the provider (prompt caching); per-turn content after the cache breakpoint. |
| Model time to first point | ≤ 900 ms | Low effort for Guide; output order puts `points` **before** `speech` so the cursor can take off while the sentence is still streaming; points are parsed incrementally from the stream. |
| Cursor flight | 200–500 ms | Starts on the first parsed point. |
| TTS first audio | ≤ 150 ms after first sentence | Speak sentence by sentence as text streams; system voice is instant and local. |
| Fast path | < 50 ms | Local intents ("open Safari", "scroll down") never call a model. |

A **speed tier** setting picks the model per mode: Guide on a fast tier (low effort, or a small/local model when available), Agent on a stronger one. The user picks; the default stays the strongest model at low effort until we have measurements.

Every stage emits an `os_signpost` interval and a line in the turn log; `Freefall --bench` replays recorded observations and prints p50/p95 per stage. A regression of more than 10 % on any stage fails the bench.

## 5. Session, turns and cancellation

```text
Session (actor, one per app run)
 └─ Turn (one question or one agent task) — a Task with children:
     ├─ perception (started on key press)
     ├─ transcription
     ├─ model stream ──► point parser ──► cursor
     │                └► sentence splitter ──► TTS
     └─ executor (Agent only), one child per action
```

- A turn is a structured-concurrency `Task`. Cancelling it cancels every child, including actions not yet started. This replaces Glide's shared cancel flag that each queued call reset (the bug where Stop didn't stop everything).
- Cancel sources: Esc Esc, a new key press, the user moving the mouse or typing during agent execution (input tagged with our own event-source id is ignored), the island's Stop button, the phone bridge.
- The bus is a single `AsyncStream<Event>` fanned out to surfaces; events are value types, so the UI can be snapshot-tested by replaying a recorded stream.

## 6. Safety pipeline (mandatory)

Every `Action` passes through ordered policies before the executor sees it. Each returns `allow`, `ask(reason)` or `deny(reason)`:

1. **Mode gate.** Guide and Live cannot produce input actions at all: they only point and speak. Only Agent can act.
2. **Hard denies.** Writing outside the home folder, deleting outside it, sending input to Octopod itself.
3. **Effect classification** by action *type and target*, not words: run in a terminal (Return in Terminal/iTerm/Warp/Ghostty…), submit (⌘↩/⌃↩ anywhere, Return in messaging apps), write to protected paths (dot-files, `~/Library`, `~/Applications`; symlinks resolved), delete/trash, purchase/payment fields, system settings, quitting with unsaved work.
4. **Label heuristics** as a tripwire only: multilingual risky-word list on the clicked element's label.
5. **Repeat / blind-click / escalation guards** *(Glide)*: block the same action repeated past a limit; refuse coordinate clicks with no visible target; after two failed steps re-plan, after three stop and ask.
6. **Untrusted content.** Screen text, web pages and MCP tool descriptions are wrapped as data; MCP servers marked untrusted require approval for every call *(Hermes)*.

Approvals are async (no blocking semaphores), appear in the island and the Agent panel, accept voice ("yes, do it"), time out to **deny**, and offer *once / this session / always for this exact action*. Unattended runs (scheduled tasks, phone) deny anything that would ask.

## 7. Model layer

```swift
protocol ModelProvider: Sendable {
  var capabilities: ModelCapabilities { get }   // vision, tools, streaming, caching, local
  func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelDelta, Error>
}
```

- `ModelRequest`: system, messages, tools, output schema, effort, image, cache hints.
- `ModelDelta`: text, tool-call fragments, structured-output fragments, usage, stop reason (including refusal), opaque `providerState`.
- Two transports cover nearly everything *(Hermes found the same)*: **Anthropic Messages** and **OpenAI-compatible chat completions**. Local servers (Ollama, LM Studio, MLX, llama.cpp) use the second with local-server tuning: one request at a time, longer first-token timeout.
- The router picks a model per mode and per speed tier, and never sends a screenshot to a provider the user didn't pick (Glide sent OpenAI users' screens to Gemini for planning).
- Conversation history is append-only so providers that bind reasoning to history stay valid.

## 8. Live voice

`RealtimeVoiceProvider` (OpenAI Realtime, Gemini Live, later local) is a richer version of Glide's protocol: an `AsyncStream` of events; explicit audio formats; capabilities for cancel, tool-call cancellation, truncate-on-interrupt (so the model knows what the user actually heard) and session resume. Real requests ("show me where…") are handed from the voice model to the core as tool calls, so Live can point using Guide's cursor.

Without a realtime provider, Live falls back to the push-to-talk pipeline (on-device STT → model → TTS), which is also what v0.1 ships.

## 9. Agent

- **Typed actions**: `enum Action { click(Target), type(text, into: Target?, submit: Bool), key(Combo), menu(path), scroll, drag, openApp, openURL, writeFile, … }` with `Target = .ref / .mark / .cell / .point`. No `[String: Any]`.
- **Batched act** with a verifier around each step *(Glide)*: a before/after `StateProbe` (front app, window, focus value, dialogs, menus) plus a small pixel fingerprint of the target window; each result reports what actually changed or `NO VISIBLE CHANGE`.
- **Undo journal**: every reversible action records its inverse (file moves, created folders, text typed into a field); the Agent panel's undo replays the journal.
- **Planner** is just another model call through the router.

## 10. Memory, skills, scheduling (v0.5–v0.6)

Adopting Hermes's designs, implemented in Swift:

- **Memory**: `MEMORY.md` (agent notes) and `USER.md` (preferences), character-capped, edited through one atomic `memory` tool; injected as a snapshot at session start so prompt caching stays valid. Session transcripts in SQLite with FTS5 for recall. Background review proposes memories; the user can review them before they're saved.
- **Skills**: `~/Library/Application Support/Freefall/skills/<name>/SKILL.md` with frontmatter; the prompt carries only names and descriptions, full skills load on demand. The recorder turns a verified, successful task into a skill with refs replaced by role + label so it replays on another machine.
- **Scheduling**: jobs in SQLite, run in fresh sessions without chat context, results delivered to the island, a notification or the phone. Scheduled runs deny anything needing approval.

## 11. Phone bridge (v0.6)

A paired companion (iOS app or chat bot) talks to a local `BridgeServer`: pairing by QR code, end-to-end encrypted, every risky action approved on the phone. The core treats the phone as another surface on the bus.

## 12. Data and privacy

| Data | Where | Default |
|---|---|---|
| API keys | Keychain, this device only | — |
| Screenshots | memory only | never written to disk |
| Transcripts | SQLite | kept 30 days, user-configurable, can be off |
| Logs | `~/Library/Logs/Freefall` | redacted: typed text and secrets masked |
| Memory, skills | Application Support | plain files the user can read and edit |

Indicators: the notch island always shows when the mic is on, when a screenshot is taken and when the agent is acting.

## 13. Testing

- `FreefallTests` binary: policy tables, action parsing, coordinate maps, prompt building, stream parsing, the cancellation tree, using the fakes in `FFPlatform`.
- **Replay**: recorded `Observation`s + model streams as fixtures; run a turn end to end without a screen or network.
- **Eval** *(Glide)*: scenario suite scored on the first actions/points against live models, run manually before releases.
- **Bench**: the latency budget above.

## 14. What we take from each codebase

| From | Keep | Avoid |
|---|---|---|
| Glide | AX refs + stale-ref resolution, OCR marks/grid fallback, menu index, per-action verification, repeat/blind-click guards, tagged input events, stop generation | 1,700-line session object, `[String: Any]` actions, semaphores/`usleep`, optional safety, planner tied to one vendor, plaintext logs |
| Clicky | Transcription-provider protocol with fallback chain, modifier-only push-to-talk on a listen-only `CGEventTap` that re-enables itself after timeouts, one click-through overlay per screen, bezier flight with tangent rotation and distance-scaled duration, cross-faded cursor states, TLS warm-up request, layered design tokens | Capturing after key release, waiting for the full answer and full TTS download before speaking, point tags at the end of free text, sending every screen each turn, transcripts to analytics, open API proxy with no auth or cost cap, auto login item, 1,000-line manager object |
| Hermes | Provider profiles + 2 transports, normalized responses with opaque state, frozen memory snapshot, SKILL.md progressive disclosure, cron isolation, MCP trust tiers, threat scanning as a tripwire | Regex-only safety as a boundary, very large surface area |

## 15. Status (December 2026)

| Area | State |
|---|---|
| Guide | Built: the octopus agent is the hand; ring / arrow / spotlight marks chosen per step, numbered step markers, click to advance |
| Live | Built: push-to-talk, and a continuing conversation (⌃⌥V) with 8-exchange memory; talking over Octopod interrupts it (its own echo is recognised and ignored) |
| Agent (§9) | Built: typed `AgentAction`, mandatory `Policy` (§6) with approvals once / this task / always (revocable in Settings) on screen, island and phone (timeout = deny), one action per turn, before/after probe, undo journal (each app's own Undo), user-override stop. Runs on Claude or the on-device model (`AgentBrain`). "Do it for me" requests are routed to it automatically (`Intent`). |
| Modules (§3) | Split: `FFKit` (types, prompts, actions, policy, intent, settings; no AppKit), `FFPerception`, `FFModels`, `FFVoice`, `FFBridge`, with `FreefallCore` as the umbrella. `AgentRunner`/`Executor` stay in the app target. |
| Not yet | `FFPlatform` protocols with fakes for replay tests, pixel fingerprint in the probe, true acoustic echo cancellation |
| Memory (§10) | Built: short-term `Conversation` (last 10 turns across Guide, Live and Agent; resets after 20 idle minutes) and long-term `Memory` (USER.md and NOTES.md, character-capped plain files). "Remember that…" / "Forget…" / "What do you remember?" are handled on the Mac; after agent tasks the model may suggest memories, which wait in Settings until kept. Secrets are refused. Injected live rather than as a per-session snapshot. Searchable history in `FFMemory` (SQLite FTS5, 30 days by default, 7/90/off; secrets masked; no screenshots): Guide searches it when a question is about the past, the agent has a `search_history` tool, and History… in the menu searches it directly. |
| Voice | Kokoro on device → ElevenLabs → system voice |
| Models | Claude (default) or Ollama on device for Guide/Live |
| Phone | FFBridge merged; Mac bridge, pairing and approvals wired |
| Five pillars | 1 Guide explanations (Clicky-style) · 2 Hermes-style agent: skills (SKILL.md, `use_skill`/`save_skill`), scheduled tasks (`Scheduler`, voice or `schedule_task`, Hermes catch-up window), recipes from tasks that worked · 3 File search (`FileIndex`: FTS5 + Ollama/Apple embeddings, PDF pages, OCR, ⌃⌥F, `search_files`) · 4 Live action: on-device listening during agent runs to steer, stop or approve by voice · 5 Agent Guard: Claude Code / Cursor hooks ask Octopod before dangerous shell commands (`CommandRisk`) |
| Agent tools | menus by title, window placement, volume (also instant commands), Vision text fallback for thin AX trees, text-field values |
| Wake word | "Octo…" on-device only, paused while Octopod listens, talks or works |
| Not yet | MCP tools, Codex/Gemini CLI guard hooks, audio/video in file search |

## 16. Build order

1. Split v0.1 into the targets above without changing behavior; add the event bus and turn cancellation.
2. Speed: perception on key press, pre-connect, streaming with points-first parsing, sentence TTS, signposts + `--bench`.
3. Surfaces from the design canvas: notch island, outlined cursor + label, command bar, menu.
4. OpenAI-compatible provider (local models) and the router.
5. Annotations (Guide v0.2), then Agent (v0.3) with the policy pipeline and verifier.
