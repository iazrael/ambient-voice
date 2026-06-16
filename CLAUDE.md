# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Layout

Two loosely-coupled components in a single repo:

- **`client/`** — macOS Swift 6.2 menu-bar app (executable target `WE`, Xcode target: macOS 26 / Tahoe). On-device ASR via Apple SpeechAnalyzer + AVCaptureSession.
- **`server/`** — Python data pipeline for distilling training pairs from `voice-history.jsonl` and QLoRA fine-tuning Qwen3-0.6B. Runs on a GPU box; the result deploys back to the client via Ollama.
- **`docs/`** — Long-form design docs (`architecture.md`, `data-pipeline.md`, `remote-voice-architecture.md`, `evaluation.md`, `configuration.md`). Authoritative when code and doc disagree, prefer code + README for user-facing behavior.
- **`docs/superpowers/`** — Internal specs + implementation plans (e.g. meeting summary design + plan).

## Build / Run / Install (Client)

All commands run from `client/`. The Makefile is the source of truth.

```bash
cd client
make setup      # one-time: create self-signed code-sign cert
make build      # swift build (debug, into .build/)
make run        # build → bundle .app → codesign → open (TCC permissions stick to .app, not Terminal)
make install    # build → copy to ~/Applications → launchd auto-start
make uninstall  # reverse of install
make run-raw    # run .build/debug/WE directly (microphone may not work — no TCC)
make clean      # swift package clean
```

`make run` is the dev loop. `make run-raw` is rarely useful (TCC refuses the unbundled binary). Logs: `tail -f ~/.we/debug.log`.

There is no `swift test` target. Tests are CLI-driven enums in `client/Sources/*Test.swift` invoked as flags on the built `WE` binary:

```bash
# From client/, after `make build`:
.build/debug/WE --test-context-capacity
.build/debug/WE --test-alternatives <wav-file>
.build/debug/WE --test-truncation <wav-file> [--locale zh-CN]
.build/debug/WE --bench-meeting <wav-file> [--locale zh-CN] [--output result.json]
.build/debug/WE --bench-voice <wav-file> [--locale zh-CN] [--output result.json]
```

These launch a minimal NSApp (`setActivationPolicy(.accessory)`) and exit when done. The `kpi-test` shell harness lives at `client/scripts/kpi-test/run_kpi.sh`.

No linter is configured. Swift compiler warnings are the de-facto lint.

## Server Pipeline

Entry points live in `server/entry/` (the `lib/` sub-steps are chained by them, do not call `lib/` directly):

```bash
# Full unattended fine-tune on GPU box (~10 min, 4 experiments default)
bash server/entry/finetune.sh --gemini-key <KEY>

# Deploy a single adapter to ollama
bash server/entry/deploy.sh --adapter <path> --base-model Qwen/Qwen3-0.6B --model-name we-polish

# Cron-merge distilled pairs across user dirs
bash server/entry/cron-merge.sh   # every 10 min via launchd
```

`server/INDEX.md` is the authoritative entry-index. Sandbox via `WE_DATA_DIR=/tmp/we-test` to avoid touching real `~/.we/`. The Python scripts use plain `python3` (no Poetry/uv); install deps per `server/FINETUNE.md`.

## Architecture (Client)

### Shell + Module pattern

`WEApp` boots `AppDelegate` → `StatusBarController` (menu bar UI) → `ModuleManager` (registry) → `WEModule` protocol. Today only `VoiceModule` implements the protocol (`onHotKeyDown` / `onHotKeyUp`); future modules (chat, files, tools) plug in the same way. See [WEModule.swift](client/Sources/WEModule.swift), [VoiceModule.swift](client/Sources/VoiceModule.swift).

### Two operating modes

1. **Dictation** — Hold Right Option (default hotkey, configurable in [HotKeyConfig.swift](client/Sources/HotKeyConfig.swift)) → `VoiceSession` captures mic audio via `AVCaptureSession` → Apple `SpeechAnalyzer` streams transcription → `VoicePipeline` runs L1 → L2 → inject → save. Ambient VAD (CoreAudio HAL) coexists via [AmbientController.swift](client/Sources/AmbientController.swift) when `ambient_enabled` is true.
2. **Meeting** — Status bar → Start Meeting. [MeetingSession.swift](client/Sources/MeetingSession.swift) is a separate orchestrator: dual-path audio (SA streaming + FluidAudio diarization buffer + on-disk WAV), real-time `TranscriptPanel`, post-stop diarization, time-overlap alignment, Markdown export via [MeetingExporter.swift](client/Sources/MeetingExporter.swift).

### L1 / L2 / Inject pipeline

[VoicePipeline.swift](client/Sources/VoicePipeline.swift) is the canonical orchestrator. L1 is currently a passthrough (trust SA). L2 is `PolishClient` → `ModelServer` (Ollama or OpenAI-compatible), which has graceful degradation (returns nil on disconnect → falls back to L1 text). Output goes to `TextInjector` (clipboard save → write → CGEvent Cmd+V → restore after 0.5s) and to `voice-history.jsonl`.

### Global hotkey gotcha

`NSEvent.addGlobalMonitorForEvents` crashes in Swift actor runtime on macOS 26. [GlobalHotKey.swift](client/Sources/GlobalHotKey.swift) uses `CGEvent.tapCreate` with a pure-C callback and bridges back to `@MainActor` via `DispatchQueue.main.async`. The macOS permission that actually gates CGEventTap is **Input Monitoring** — Accessibility is required but not sufficient. Many users miss this; the README + INSTALL.txt call it out explicitly.

### Why AVCaptureSession, not AVAudioEngine

`AVAudioEngine.installTap` silently never fires for some Bluetooth devices (e.g. vivo TWS 4 Hi-Fi). AVCaptureSession works across all input devices; see `docs/architecture.md` "Audio Pipeline".

### Configuration and data dir

- `~/.we/` is the single data root. **All access goes through [WEDataDir.swift](client/Sources/WEDataDir.swift)** — never write `~/.we/<literal>` paths inline. The enum documents the full directory tree (active + archive subdirs).
- [RuntimeConfig.swift](client/Sources/RuntimeConfig.swift) loads `~/.we/config.json` and hot-reloads via `DispatchSource.makeFileSystemObjectSource` on `.write` events. Always read config via `RuntimeConfig.shared.<config>Config`; don't read the JSON yourself.
- [Logger.swift](client/Sources/Logger.swift) writes to `~/.we/debug.log` with 5MB auto-trim. Use `Logger.log("Tag", "message")` — pick a short Tag that identifies the subsystem (matches grep patterns in `docs/`).

### LLM gateway

[ModelServer.swift](client/Sources/ModelServer.swift) is the single LLM client; both `PolishClient` and `SummaryClient` route through it. Singleton with health-check Task (default 30s, configurable). Supports Ollama (`/api/generate`) and OpenAI-compatible (`/v1/chat/completions`). The model name can be overridden per-call — see `generate(prompt:systemPrompt:model:)` signature.

[SummaryClient.swift](client/Sources/SummaryClient.swift) + [MeetingSummaryWriter.swift](client/Sources/MeetingSummaryWriter.swift) are the meeting-summary feature. `buildPrompt` (pure, truncates from oldest, never silent-truncates) and `buildSummaryMarkdown` (pure) are split out for unit testing; only the `write` step is IO.

### Remote voice input

[RemoteInbox.swift](client/Sources/RemoteInbox.swift) listens on `:9800` (configurable via `remote` section) when `remote.enabled` is true. Audio sent over Tailscale from a Windows client is injected into the focused app like local dictation. See `docs/remote-voice-architecture.md`.

## Server ↔ Client Data Contract

The training data flywheel is the spine of the project:

```
~/.we/voice-history.jsonl       (client writes, raw + L1 + L2 + words + audio path)
   ↓
server/lib/gen_distill_gemini.py   (Gemini corrects SA + 0.6B output)
server/lib/merge_pairs.py          (merges whisper + gemini + human corrections)
   ↓
server/lib/train_qlora.py          (QLoRA fine-tunes Qwen3-0.6B)
   ↓
server/entry/deploy.sh             (→ ollama model "we-polish")
   ↓
~/.we/config.json                  (server.model = "we-polish" — config hot-reloads, no app restart)
```

Path constants in `server/lib/paths.py` mirror `WEDataDir.swift` 1:1; the table at the bottom of `server/INDEX.md` is the authoritative mapping. **The polish system prompt must match between training (`--system-prompt` flag) and runtime (`polish.system_prompt` in config)** — drift here is the most common silent quality regression.

## Conventions Worth Knowing

- **Pure-function / side-effect split** is a deliberate pattern in this codebase. See `SummaryClient.buildPrompt` (pure) vs `ModelServer.generate` (IO), and `MeetingSummaryWriter.buildSummaryMarkdown` (pure) vs `MeetingSummaryWriter.write` (IO). New utilities should follow the same split so the pure part can be exercised by `--test-*` enums without touching disk/network.
- **Singletons are deliberate** (`PolishClient.shared`, `ModelServer.shared`, `SummaryClient.shared`, `RuntimeConfig.shared`, `VoiceHistory`, `Logger`). Don't introduce DI containers.
- **All logging goes to `Logger.log("Tag", "message")`**, never `print` or `os.Logger`. Tests can use `print` (they exit the process anyway).
- **`@MainActor` discipline**: any UI-touching type is `@MainActor`. CGEventTap callbacks dispatch back to main explicitly.
- **Swift 6.2 strict concurrency**: actor isolation is enforced. `Sendable` conformance on data types crossing actor boundaries (see `MeetingSegment`, `MeetingResult`, `TranscriptionResult`).
- **Commit messages** follow conventional commits (`feat:`, `fix:`, `refactor:`, etc.). Co-Authored-By footer is suppressed globally per `~/.claude/settings.json`.

## Common Permission Pitfalls

The README's `Note: Input Monitoring` callout is real. If a user reports the hotkey does nothing:
1. System Settings → Privacy & Security → **Input Monitoring** (not Accessibility) must list WE.
2. WE must have been launched as a real `.app` bundle (LaunchServices-registered), not as a raw binary — that's why `make run` is the right dev loop.

If mic capture silently returns nothing: WE needs Microphone permission *and* must be launched as a bundle (TCC is per-bundle-id, per-code-signer).

## Quick-Reference File Index

| Concern | File |
|---|---|
| App entry / CLI test modes | [WEApp.swift](client/Sources/WEApp.swift) |
| Module protocol | [WEModule.swift](client/Sources/WEModule.swift) |
| Dictation state machine | [VoiceModule.swift](client/Sources/VoiceModule.swift) |
| Audio capture + SA streaming | [VoiceSession.swift](client/Sources/VoiceSession.swift) |
| L1 → L2 → inject → save | [VoicePipeline.swift](client/Sources/VoicePipeline.swift) |
| Meeting orchestrator | [MeetingSession.swift](client/Sources/MeetingSession.swift) |
| LLM client (Ollama + OpenAI) | [ModelServer.swift](client/Sources/ModelServer.swift) |
| Hot config + hot reload | [RuntimeConfig.swift](client/Sources/RuntimeConfig.swift) |
| `~/.we/` directory tree | [WEDataDir.swift](client/Sources/WEDataDir.swift) |
| Global hotkey (CGEventTap) | [GlobalHotKey.swift](client/Sources/GlobalHotKey.swift) |
| Status bar UI | [StatusBarController.swift](client/Sources/StatusBarController.swift) |
| Meeting summary orchestrator | [SummaryClient.swift](client/Sources/SummaryClient.swift) |
| Meeting summary markdown + atomic write | [MeetingSummaryWriter.swift](client/Sources/MeetingSummaryWriter.swift) |
| Server entry-index | [server/INDEX.md](server/INDEX.md) |
| Server fine-tune walkthrough | [server/FINETUNE.md](server/FINETUNE.md) |
| Client architecture deep-dive | [docs/architecture.md](docs/architecture.md) |
| Data flow (client → distill → train) | [docs/data-pipeline.md](docs/data-pipeline.md) |
| Remote voice architecture | [docs/remote-voice-architecture.md](docs/remote-voice-architecture.md) |
| Configuration reference | [docs/configuration.md](docs/configuration.md) |
