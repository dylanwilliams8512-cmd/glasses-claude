# Glasses Claude (prototype)

Ray-Ban Meta Gen 2 glasses -> iPhone app -> Claude -> answer spoken back through the glasses.
Built on Meta's Wearables Device Access Toolkit (DAT). Started 2026-12-09.

## Plan

**Platform:** iOS (Dylan's phone is an iPhone). **Hardware:** plain Ray-Ban Meta Gen 2, so audio output only, no HUD.

**Brain (changed 2026-12-09, Dylan: "send it to you instead to save money"):** the phone sends the photo and question to a small relay on Dylan's PC (`server/relay.mjs`). The relay runs headless Claude Code (`claude -p`) on his claude.ai login: no API key, no per-question bill, just the subscription's usage limits. The direct-API client stays in `Core` as an option but isn't the default.

```
double tap on glasses touchpad  (or in-app button)
  -> 1. photo from glasses camera          (DAT camera.photo, mic NOT on HFP yet)
  -> 2. spoken question via glasses mic    (Bluetooth HFP + Apple on-device speech recognition)   [voice mode only]
  -> 3. POST photo + question to the relay on the PC (Tailscale, bearer token)
        relay -> claude -p (Read tool only, locked to a temp folder holding just the photo)
  -> 4. answer shown on phone + spoken     (AVSpeechSynthesizer over Bluetooth to the glasses)
```

- **Why the photo comes first:** Meta's SDK drops still photos while the glasses mic is on HFP (meta-wearables-dat-ios issue #260, unfixed in 1.1.0).
- **Why a double tap:** while a DAT session runs, the glasses keep the single tap and tap-and-hold for themselves. A capture press during a stream paused the session in issue #312.
- **Relay lockdown:**
  - Only the Read tool, with no Bash, Edit or Write.
  - No MCP servers, no user or project settings, and sessions aren't saved.
  - Claude runs in a fresh temp folder containing only the photo, which is deleted before the reply goes back.
  - One question at a time. A bearer token is required (24+ characters, timing-safe compare).
  - It listens on 127.0.0.1 unless `GLASSES_HOST` says otherwise.
  - Live test (2026-12-09): an injected "read my CLAUDE.md" request came back BLOCKED.

**Modes:**
- **Voice:** ask out loud, hear the answer.
- **Silent:** no mic. A fixed or typed question, with the answer on the phone screen.
- **Whisper:** same as silent, with the answer also read out at low volume.

## Running the relay (PC)

**Easy way (Windows):** `powershell -ExecutionPolicy Bypass -File server/start-relay.ps1`. On first run it makes a token, saves it to `%USERPROFILE%\.glasses-relay\token` (readable by your user only), and prints it once for the phone. It always binds to 127.0.0.1. The phone reaches it through **Tailscale Serve** (`tailscale serve --bg 8787` once, in an Admin terminal), which gives a real HTTPS address like `https://dorm-pc.tail1234.ts.net`. Plain `http://100.x` may be blocked by iOS App Transport Security, because Tailscale's 100.64/10 range isn't a "local" network to iOS. Tested 2026-12-09: health 200, no-token ask 401.

Manual way:

```
cd server
node relay.mjs --new-token                          # prints a token; paste it into the phone app, keep it out of notes
GLASSES_TOKEN=<token> GLASSES_HOST=<tailscale ip> node relay.mjs
```
Needs Node 18+ and Claude Code logged in on that PC. On Windows PowerShell, set the env vars with `$env:GLASSES_TOKEN = "..."` first.

## Code layout
- `server/`: the relay. Node, no dependencies. `node --test test/` runs it.
- `Core/`: the Swift package, Foundation only, so it builds and tests on Linux too.
  - RelayClient (the default brain) and ClaudeClient (direct API, optional).
  - The ask pipeline: a stage machine behind protocols.
  - A cost estimator for the API option.
  - `GlassesController`: the glasses connection state machine (registration, connect with deadline and cancel, pause, failures, stale-photo guard), with Meta's SDK behind the `GlassesDriver` protocol. Tested on Linux against `FakeGlasses`.
- `App/`: the SwiftUI iOS app (XcodeGen `project.yml`, MockDeviceKit tests in `GlassesClaudeTests`). Real adapters: `MetaGlassesDriver` (the DAT session, camera and inputs, translated into `GlassesEvent`s), the HFP mic plus SFSpeechRecognizer, AVSpeechSynthesizer, Keychain storage for the relay token, and a settings screen.

## Status (2026-12-10)

| Piece | State |
|---|---|
| Relay server | **Working.** 14/14 tests. Live through real Claude Code: ~3.8 s per photo question; reads outside the photo folder are blocked. |
| Swift core (RelayClient, ClaudeClient, pipeline, cost, GlassesController) | **Compiled and tested** on Swift 6.4.3 (WSL Ubuntu) and in CI: 79 tests, 0 failures (2 live tests skipped unless enabled). |
| Full chain, minus glasses | **Working.** Swift pipeline, then relay, then real Claude Code, then answer: 4.3 s (`RelayClientTests.testLiveRelayFullPipeline`). |
| iPhone app (`App/`) | **Compiles** on GitHub's macOS runner (Xcode 26.6, iOS simulator), every push. Not yet run on a phone. |
| MockDeviceKit tests (`App/GlassesClaudeTests`) | **Mock glasses connect** since 2026-12-10 (fix 49ae0c3: XcodeGen's `info:` block had been regenerating Info.plist, so the app never shipped its MWDAT config). Run by the `mock-diagnostics` workflow on `App/**` pushes; not yet back in the main `tests` workflow. Camera/photo path in progress. |
| CI | Green path: Linux (Swift core, relay) plus a macOS build-for-testing of the app. Repo is public, so macOS minutes are free. |
| Real glasses | Missing hardware. Also needs a verified Meta developer account, a way to install the app, and Tailscale. |

## Known risks to check on real glasses
- **Installing on iOS 27:** SideStore (refreshes on the phone) was last reported working on iOS 26.5; nothing found for iOS 27. Fallback: AltStore with AltServer on the dorm PC, refreshing over Wi-Fi or a USB cable every 7 days.
- **Transport:** MWDATCore 1.1.0 checks Info.plist keys per link level, with fallback. The app ships the same link keys as Meta's CameraAccess sample (`NSLocalNetworkUsageDescription`, `NSBonjourServices` `_bonjour._tcp`, Bluetooth background modes). Wi-Fi links likely need the Hotspot and Wi-Fi-info entitlements, which a free Apple ID can't sign, so a free-account build is probably Bluetooth-only (unverified on hardware). Cost of the keys: one Local Network permission prompt.
- **Camera warm-up:** the camera is woken with a short stream, so the LED shows briefly at session start. After that, single photos only.
- **Inputs after a photo:** per Meta's BirdSpotter, a photo drops the inputs capability. The app re-attaches it after every photo.
- **Mic and photos:** photo first, then mic (issue #260). Mic released before the next photo.

## Dev notes (Windows PC)
- **Swift on Linux:** `~/.local/share/swiftly` in WSL Ubuntu, installed with swiftly without sudo (signature checked). Run `source ~/.local/share/swiftly/env.sh` first. Build from a copy in `/tmp`; building on `/mnt/c` is slow.
- **Portable Node in WSL:** `~/node-dl/node-v22.12.0-linux-x64` (SHA-256 checked).
- **Live relay test from WSL:** run the relay with that Node, `CLAUDE_BIN=/mnt/c/Users/dylan/.local/bin/claude.exe`, and `GLASSES_TMP` on `/mnt/c`, then run `RELAY_URL=http://127.0.0.1:8799 RELAY_TOKEN=... swift test`.
- **From Git Bash:** prefix `wsl.exe` calls with `MSYS_NO_PATHCONV=1`, or Linux paths get mangled.
- **No `--bare`:** don't use `--bare` on `claude -p`. It skips the keychain, so the claude.ai login fails.

## Needs Dylan
- **Tailscale** on the relay PC and the iPhone.
- **A verified Meta developer account**, required since Dec 9, 2026.
- **The glasses.**
