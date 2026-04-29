# Gerer Buddy

Gerer Buddy is a macOS menu bar companion app. It listens with push-to-talk, captures the current screen context, sends the transcript and screenshots through an authenticated Cloudflare Worker to Grok, and speaks the response with ElevenLabs TTS. Grok can include `[POINT:x,y:label:screenN]` tags so the purple buddy cursor can fly to and point at visible UI elements across connected displays.

The app is menu bar-only: no Dock icon and no main app window.

## Prerequisites

- macOS 14.2+ for ScreenCaptureKit
- Xcode 15+
- Node.js 18+ for the Cloudflare Worker
- A Cloudflare account
- API keys for xAI, AssemblyAI, and ElevenLabs

## Worker Setup

All production AI API access goes through the Worker. Do not put production provider API keys in the app bundle.

```bash
cd worker
npm install

npx wrangler secret put XAI_API_KEY
npx wrangler secret put ASSEMBLYAI_API_KEY
npx wrangler secret put ELEVENLABS_API_KEY
npx wrangler secret put GERER_BUDDY_PROXY_TOKEN

npx wrangler deploy
```

Set the non-secret ElevenLabs voice ID in `worker/wrangler.toml`:

```toml
[vars]
ELEVENLABS_VOICE_ID = "your-voice-id-here"
```

For local Worker development, create `worker/.dev.vars` with matching values:

```dotenv
XAI_API_KEY=xai-...
ASSEMBLYAI_API_KEY=...
ELEVENLABS_API_KEY=...
ELEVENLABS_VOICE_ID=...
GERER_BUDDY_PROXY_TOKEN=local-dev-token-change-me
```

Then run:

```bash
cd worker
npx wrangler dev
```

## App Configuration

The app reads the Worker URL and bearer token from `gerer-buddy/Info.plist`:

- `GererBuddyWorkerBaseURL`
- `GererBuddyWorkerProxyToken`

For local development, the defaults point to `http://127.0.0.1:8787` and `local-dev-token-change-me`. For deployed builds, replace both with the deployed Worker URL and a real proxy token that matches the `GERER_BUDDY_PROXY_TOKEN` Worker secret.

## Build And Run

Open the project in Xcode:

```bash
open gerer-buddy.xcodeproj
```

In Xcode:

1. Select the `gerer-buddy` scheme.
2. Set your signing team under Signing & Capabilities.
3. Build and run with Cmd+R.

Do not use terminal `xcodebuild` for routine local runs. The app needs macOS privacy permissions, and rebuilding/running it from the terminal can invalidate TCC permission state.

## Permissions

Gerer Buddy asks for:

- Microphone access for push-to-talk voice capture.
- Accessibility access for the global Control+Option shortcut and optional system actions.
- Screen Recording access for screenshots.
- ScreenCaptureKit screen-content access for display capture.

## Architecture

- SwiftUI app with AppKit bridging for `NSStatusItem`, custom `NSPanel` windows, and cursor overlay behavior.
- `CompanionManager.swift` owns the main push-to-talk, screenshot, Grok, TTS, tutorial, Agent Mode, and overlay state machine.
- `CompanionScreenCaptureUtility.swift` captures and labels all connected displays.
- `GrokAPI.swift`, `ElevenLabsTTSClient.swift`, and `AssemblyAIStreamingTranscriptionProvider.swift` call the Worker proxy.
- `worker/src/index.ts` exposes `POST /chat`, `POST /tts`, and `POST /transcribe-token`.

For the full architecture and coding-agent instructions, read `AGENTS.md`.
