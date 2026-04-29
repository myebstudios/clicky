# Gerer Buddy - Agent Instructions

<!-- This is the single source of truth for all AI coding agents. CLAUDE.md is a symlink to this file. -->
<!-- AGENTS.md spec: https://github.com/agentsmd/agents.md — supported by Claude Code, Cursor, Copilot, Gemini CLI, and others. -->

## Overview

macOS menu bar companion app. Lives entirely in the macOS status bar (no dock icon, no main window). Clicking the menu bar icon opens a custom floating panel with companion voice controls. Uses push-to-talk (ctrl+option) to capture voice input, transcribes it via AssemblyAI streaming, and sends the transcript + a screenshot of the user's screen to Grok (xAI). Grok responds with text (streamed via SSE) and voice (ElevenLabs TTS). A purple cursor overlay can fly to and point at UI elements Grok references on any connected monitor.

All API keys live on a Cloudflare Worker proxy — nothing sensitive ships in the app.

## Architecture

- **App Type**: Menu bar-only (`LSUIElement=true`), no dock icon or main window
- **Framework**: SwiftUI (macOS native) with AppKit bridging for menu bar panel and cursor overlay
- **Pattern**: MVVM with `@StateObject` / `@Published` state management
- **AI Chat**: xAI Grok (grok-2-vision-1212 default) via Cloudflare Worker proxy with SSE streaming
- **Speech-to-Text**: AssemblyAI streaming via Cloudflare Worker proxy, with Apple Speech as the native fallback
- **Text-to-Speech**: ElevenLabs (`eleven_flash_v2_5` model) via Cloudflare Worker proxy
- **Screen Capture**: ScreenCaptureKit (macOS 14.2+), multi-monitor support
- **Voice Input**: Push-to-talk via `AVAudioEngine` + pluggable transcription-provider layer. System-wide keyboard shortcut via listen-only CGEvent tap.
- **Element Pointing**: Grok embeds `[POINT:x,y:label:screenN]` tags in responses. The overlay parses these, maps coordinates to the correct monitor, and animates the purple cursor along a bezier arc to the target.
- **Concurrency**: `@MainActor` isolation, async/await throughout
- **Analytics**: PostHog via `GererBuddyAnalytics.swift`

### API Proxy (Cloudflare Worker)

The app never calls external APIs directly. All requests go through a Cloudflare Worker (`worker/src/index.ts`) that holds the real API keys as secrets. The Worker requires `Authorization: Bearer <GERER_BUDDY_PROXY_TOKEN>` on every app request.

| Route | Upstream | Purpose |
|-------|----------|---------|
| `POST /chat` | `api.x.ai/v1/chat/completions` | Grok vision + streaming chat |
| `POST /tts` | `api.elevenlabs.io/v1/text-to-speech/{voiceId}` | ElevenLabs TTS audio |
| `POST /transcribe-token` | `streaming.assemblyai.com/v3/token` | Fetches a short-lived (480s) AssemblyAI websocket token |

Worker secrets: `XAI_API_KEY`, `ASSEMBLYAI_API_KEY`, `ELEVENLABS_API_KEY`, `GERER_BUDDY_PROXY_TOKEN`
Worker vars: `ELEVENLABS_VOICE_ID`

### Key Architecture Decisions

**Menu Bar Panel Pattern**: The companion panel uses `NSStatusItem` for the menu bar icon and a custom borderless `NSPanel` for the floating control panel. This gives full control over appearance (dark, rounded corners, custom shadow) and avoids the standard macOS menu/popover chrome. The panel is non-activating so it doesn't steal focus. A global event monitor auto-dismisses it on outside clicks.

**Cursor Overlay**: A full-screen transparent `NSPanel` hosts the purple cursor companion. It's non-activating, joins all Spaces, and never steals focus. The cursor position, response text, waveform, and pointing animations all render in this overlay via SwiftUI through `NSHostingView`.

**Global Push-To-Talk Shortcut**: Background push-to-talk uses a listen-only `CGEvent` tap instead of an AppKit global monitor so modifier-based shortcuts like `ctrl + option` are detected more reliably while the app is running in the background.

**Shared URLSession for AssemblyAI**: A single long-lived `URLSession` is shared across all AssemblyAI streaming sessions (owned by the provider, not the session). Creating and invalidating a URLSession per session corrupts the OS connection pool and causes "Socket is not connected" errors after a few rapid reconnections.

**Transient Cursor Mode**: When "Show Gerer Buddy" is off, pressing the hotkey fades in the cursor overlay for the duration of the interaction (recording → response → TTS → optional pointing), then fades it out automatically after 1 second of inactivity.

**Agent Mode**: Actionable requests can run through a bounded multi-step agent loop owned by `AgentRuntime`. Agent Mode uses structured JSON turns (`AgentTurn` / `AgentAction`) rather than text tags. The main buddy remains anchored to the user's cursor while a temporary worker buddy appears beside it, publishes task status and timeline events, executes one terminal/browser/MCP action per step, verifies visible or tool results, waits for the UI to settle, re-screenshots, and stops on structured `done`, `abort`, cancellation, or the step cap. Coordinate click automation is disabled.

**Guided Tutorial Mode**: "How do I..." teaching requests are treated as guided help, not permission to act. Buddy asks Grok for one `[TUTORIAL_STEP]` at a time, points with `[POINT]` when useful, waits between steps, and continues until `[TUTORIAL_DONE]` or interruption.

**Screen-Aware Wandering**: When enabled from the panel, each idle wandering session generates one batch of comments from the current screen screenshot instead of using the generic personality phrase pool, then rotates through that batch for the rest of the session.

**Character Animation & Personality**: The buddy cursor uses a layered asset approach (`BuddyCursorBodyIdle` + `BuddyCursorEyes`) to enable sophisticated character animations. The cloud body rotates continuously while the eyes stay upright and perform snappy vertical blinks. An **Idle Wandering** personality triggers after 30s of mouse inactivity — the buddy swoops to random screen locations and shows one note per stop, with each new position spaced 30 seconds apart inside the same session. Any mouse movement interrupts wandering, pulls the buddy back to the user, and re-arms the next wandering session.

## Key Files

| File | Lines | Purpose |
|------|-------|---------|
| `GererBuddyApp.swift` | ~89 | Menu bar app entry point. Uses `@NSApplicationDelegateAdaptor` with `CompanionAppDelegate` which creates `MenuBarPanelManager` and starts `CompanionManager`. No main window — the app lives entirely in the status bar. |
| `CompanionManager.swift` | ~2925 | Central state machine. Owns dictation, shortcut monitoring, Grok API, ElevenLabs TTS, MCP registry, terminal command execution, and overlay management. Tracks voice state (idle/listening/processing/responding), conversation history, model selection, cursor visibility, tutorial sequencing, screen-aware wandering state, and visible Agent Mode worker-task state. Coordinates the full push-to-talk → screenshot → Grok → TTS → pointing pipeline and bridges Agent Mode runtime events into UI/session state. |
| `AgentRuntime.swift` | ~442 | Dedicated Agent Mode runtime. Owns the bounded perceive → model → structured action → verify loop, MCP tool execution, shell/browser action handling, screenshot-diff verification, per-step status/timeline events, and final task result returned to `CompanionManager`. |
| `AgentTurn.swift` | ~146 | Structured Agent Mode JSON contract. Defines `AgentTurn`, `AgentAction`, and `AgentDirective` for shell, browser, MCP tool, wait, done, and abort actions. |
| `AgentToolPolicy.swift` | ~60 | Fast-personal Agent Mode policy classifier. Wraps `ComputerUseExecutor` shell classification and applies MCP mutating-name heuristics for timeline and verification decisions. |
| `AgentVerifier.swift` | ~105 | First-class Agent Mode verification helpers. Accepts or rejects shell, browser, MCP, wait, done, and abort results based on tool output and screenshot signatures. |
| `AgentWorkspaceStore.swift` | ~55 | Local Agent Mode workspace context under Application Support. Creates and reads user-editable `AGENTS.md`, `USER.md`, `TOOLS.md`, and `MEMORY.md` files with a prompt-size cap. |
| `MenuBarPanelManager.swift` | ~243 | NSStatusItem + custom NSPanel lifecycle. Creates the menu bar icon, manages the floating companion panel (show/hide/position), installs click-outside-to-dismiss monitor. |
| `CompanionPanelView.swift` | ~1792 | SwiftUI panel content for the menu bar dropdown. Shows companion status, push-to-talk instructions, model picker (Grok), Agent Mode controls, screen-aware wandering toggle, permissions UI, MCP "Apps & Tools" toggles, and quit button. Dark aesthetic using `DS` design system. |
| `OverlayWindow.swift` | ~1295 | Full-screen transparent overlay hosting the purple cursor, Agent Mode worker buddy, response text, waveform, and spinner. Handles cursor animation, element pointing with bezier arcs, multi-monitor coordinate mapping, character blinking/rotation, generic idle wandering, and per-session screen-aware idle note queues. |
| `CompanionResponseOverlay.swift` | ~217 | SwiftUI view for the response text bubble and waveform displayed next to the cursor in the overlay. |
| `CompanionScreenCaptureUtility.swift` | ~222 | Multi-monitor screenshot capture using ScreenCaptureKit. Returns labeled image data for each connected display. Includes coordinate mapping for AppKit and Core Graphics. |
| `ComputerUseExecutor.swift` | ~379 | Terminal command executor for `[SHELL:...]` directives. Classifies commands, blocks dangerous patterns, runs safe read-only commands immediately, applies a cancel window for state-changing commands, captures output, enforces timeout, and writes an audit log. |
| `MCPRegistry.swift` | ~465 | Discovery and activation state for Model Context Protocol servers. Reads Claude Desktop config and the Affinity by Canva Claude Extension manifest, supports stdio environment variables, manages persistence of enabled servers, and surfaces them to the system prompt. |
| `BuddySessionStore.swift` | ~291 | Persistent log of chat sessions and turn screenshots. Handles JSON serialization to Application Support, cleanup of session image subdirectories, and deterministic compaction of older replayed turns. |
| `BuddyDictationManager.swift` | ~866 | Push-to-talk voice pipeline. Handles microphone capture via `AVAudioEngine`, provider-aware permission checks, keyboard/button dictation sessions, transcript finalization, shortcut parsing, contextual keyterms, and live audio-level reporting for waveform feedback. |
| `BuddyTranscriptionProvider.swift` | ~58 | Protocol surface and provider factory for voice transcription backends. Resolves provider based on `VoiceTranscriptionProvider` in Info.plist — AssemblyAI or Apple Speech. |
| `AssemblyAIStreamingTranscriptionProvider.swift` | ~478 | Streaming transcription provider. Fetches temp tokens from the Cloudflare Worker, opens an AssemblyAI v3 websocket, streams PCM16 audio, tracks turn-based transcripts, and delivers finalized text on key-up. Shares a single URLSession across all sessions. |
| `AppleSpeechTranscriptionProvider.swift` | ~147 | Local fallback transcription provider backed by Apple's Speech framework. |
| `BuddyAudioConversionSupport.swift` | ~108 | Audio conversion helpers. Converts live mic buffers to PCM16 mono audio and builds WAV payloads for upload-based providers. |
| `GlobalPushToTalkShortcutMonitor.swift` | ~132 | System-wide push-to-talk monitor. Owns the listen-only `CGEvent` tap and publishes press/release transitions. |
| `GrokAPI.swift` | ~291 | Grok vision API client with streaming (SSE) and non-streaming modes. TLS warmup optimization, image MIME detection, conversation history support. |
| `ElevenLabsTTSClient.swift` | ~81 | ElevenLabs TTS client. Sends text to the Worker proxy, plays back audio via `AVAudioPlayer`. Exposes `isPlaying` for transient cursor scheduling. |
| `DesignSystem.swift` | ~880 | Design system tokens — colors, corner radii, shared styles. All UI references `DS.Colors`, `DS.CornerRadius`, etc. |
| `GererBuddyAnalytics.swift` | ~121 | PostHog analytics integration for usage tracking. |
| `WindowPositionManager.swift` | ~262 | Window placement logic, Screen Recording permission flow, and accessibility permission helpers. |
| `AppBundleConfiguration.swift` | ~28 | Runtime configuration reader for keys stored in the app bundle Info.plist. |
| `worker/src/index.ts` | ~294 | Authenticated Cloudflare Worker proxy. Three routes: `/chat` (Grok), `/tts` (ElevenLabs), `/transcribe-token` (AssemblyAI temp token). |

## Build & Run

```bash
# Open in Xcode
open gerer-buddy.xcodeproj

# Select the gerer-buddy scheme, set signing team, Cmd+R to build and run

# Known non-blocking warnings: Swift 6 concurrency warnings,
# deprecated onChange warning in OverlayWindow.swift. Do NOT attempt to fix these.
```

**Do NOT run `xcodebuild` from the terminal** — it invalidates TCC (Transparency, Consent, and Control) permissions and the app will need to re-request screen recording, accessibility, etc.

## Cloudflare Worker

```bash
cd worker
npm install

# Add secrets
npx wrangler secret put XAI_API_KEY
npx wrangler secret put ASSEMBLYAI_API_KEY
npx wrangler secret put ELEVENLABS_API_KEY
npx wrangler secret put GERER_BUDDY_PROXY_TOKEN

# Deploy
npx wrangler deploy

# Local dev (create worker/.dev.vars with your keys)
npx wrangler dev
```

## Code Style & Conventions

### Variable and Method Naming

IMPORTANT: Follow these naming rules strictly. Clarity is the top priority.

- Be as clear and specific with variable and method names as possible
- **Optimize for clarity over concision.** A developer with zero context on the codebase should immediately understand what a variable or method does just from reading its name
- Use longer names when it improves clarity. Do NOT use single-character variable names
- Example: use `originalQuestionLastAnsweredDate` instead of `originalAnswered`
- When passing props or arguments to functions, keep the same names as the original variable. Do not shorten or abbreviate parameter names. If you have `currentCardData`, pass it as `currentCardData`, not `card` or `cardData`

### Code Clarity

- **Clear is better than clever.** Do not write functionality in fewer lines if it makes the code harder to understand
- Write more lines of code if additional lines improve readability and comprehension
- Make things so clear that someone with zero context would completely understand the variable names, method names, what things do, and why they exist
- When a variable or method name alone cannot fully explain something, add a comment explaining what is happening and why

### Swift/SwiftUI Conventions

- Use SwiftUI for all UI unless a feature is only supported in AppKit (e.g., `NSPanel` for floating windows)
- All UI state updates must be on `@MainActor`
- Use async/await for all asynchronous operations
- Comments should explain "why" not just "what", especially for non-obvious AppKit bridging
- AppKit `NSPanel`/`NSWindow` bridged into SwiftUI via `NSHostingView`
- All buttons must show a pointer cursor on hover
- For any interactive element, explicitly think through its hover behavior (cursor, visual feedback, and whether hover should communicate clickability)

### Do NOT

- Do not add features, refactor code, or make "improvements" beyond what was asked
- Do not add docstrings, comments, or type annotations to code you did not change
- Do not try to fix the known non-blocking warnings (Swift 6 concurrency, deprecated onChange)
- Do not rename the project directory or scheme unless explicitly requested (renamed to gerer-buddy per request)
- Do not run `xcodebuild` from the terminal — it invalidates TCC permissions

## Git Workflow

- Branch naming: `feature/description` or `fix/description`
- Commit messages: imperative mood, concise, explain the "why" not the "what"
- Do not force-push to main

## Self-Update Instructions

<!-- AI agents: follow these instructions to keep this file accurate. -->

When you make changes to this project that affect the information in this file, update this file to reflect those changes. Specifically:

1. **New files**: Add new source files to the "Key Files" table with their purpose and approximate line count
2. **Deleted files**: Remove entries for files that no longer exist
3. **Architecture changes**: Update the architecture section if you introduce new patterns, frameworks, or significant structural changes
4. **Build changes**: Update build commands if the build process changes
5. **New conventions**: If the user establishes a new coding convention during a session, add it to the appropriate conventions section
6. **Line count drift**: If a file's line count changes significantly (>50 lines), update the approximate count in the Key Files table

Do NOT update this file for minor edits, bug fixes, or changes that don't affect the documented architecture or conventions.
