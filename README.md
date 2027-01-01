<p align="center"><img src="docs/icon.png" width="128" alt="Tokometer icon"></p>

# Tokometer

A tiny macOS menu bar app that shows how fast your coding agents are generating, in **tokens per second**, per model, for **Claude Code**, **Codex**, **GitHub Copilot** (CLI), **Antigravity**, **OpenCode**, **Grok Build**, **pi**, **OMP** (oh-my-pi), **Gemini CLI**, **Qwen Code**, **Kimi Code**, **Kilo Code**, **MiMo Code**, **Cline**, **Goose**, **Hermes**, **Devin** (CLI) and **Junie**.

<p align="center">
  <img src="docs/demo.gif" width="520" alt="Tokometer in the menu bar: live tokens per second per model, with a warning when a model is slower than usual (demo data)">
</p>

No API keys, no proxies, no network access. Tokometer only reads the session logs these tools already write to your home directory.

## Features

- Live tokens/sec of the most recently active model right in the menu bar (or pin any model)
- Per-model median, p90, response count, token volume and a sparkline
- **Compared with usual:** each model's recent speed is shown against its own 7-day median (↑12% green, ↓18% orange/red), and the menu bar gets an arrow when the current model is clearly off its usual pace
- **History:** 15 min / 1 h / 24 h windows from individual responses, plus 7 day / 30 day windows from daily summaries
- **Status:** the panel shows when logs are being scanned, and warns when a tool's recent logs can't be read or change without any reply being found in them (usually a changed log format).
- Collapsible providers: click a provider header to fold its models into a one-line summary
- Resizable panel: drag the handle in the bottom-right corner, double-click it to reset
- Fast incremental scanning: only newly appended log data is read
- **Settings** (gear in the panel): model name in the menu bar, launch at login, and which tools are shown

## Install

Requires an Apple Silicon Mac with macOS 14 or later.

**With Homebrew:**

```bash
brew tap dzeveckij/tokometer https://github.com/dzeveckij/tokometer
brew install --cask tokometer
```

**From a release:** download `Tokometer-<version>.zip` from [Releases](https://github.com/dzeveckij/tokometer/releases), unzip, and move `Tokometer.app` to Applications. The app is not notarized, so macOS blocks the first launch. Allow it in **System Settings → Privacy & Security → Open Anyway**, or run:

```bash
xattr -dr com.apple.quarantine /Applications/Tokometer.app
```

**From source** (needs Xcode 16 or the Swift 6 toolchain):

```bash
git clone https://github.com/dzeveckij/tokometer.git
cd tokometer
./build.sh --install   # builds, copies to ~/Applications and launches
```

## How it measures

Speed is **output tokens ÷ wall-clock time** of a single model response, measured from when the request started (your prompt or the previous tool result) to when the response finished. That includes time to first token, so it reflects how fast the agent *feels*, not raw decode speed.

| Tool | Reads | Tokens | Timing |
|---|---|---|---|
| Claude Code | `~/.claude/projects/**/*.jsonl` | `message.usage.output_tokens` | parent prompt/tool result → last content block of the message |
| Codex | `~/.codex/sessions/`, `~/.codex/archived_sessions/` | `token_usage_record.usage.output_tokens` | last input (task start, tool output, user message) → usage record |
| GitHub Copilot CLI | `~/.copilot/session-state/*/events.jsonl` (or `$COPILOT_HOME`) | `session.usage_record` `outputTokens` | the event's `duration`: the model call, tools excluded |
| Antigravity | `~/.gemini/antigravity*/conversations/*.db` (app, CLI, IDE, Insiders) and `~/.t3/userdata/providers/antigravity/*/*/conversations/*.db` (run from T3 Code) | step metadata usage | step created → step completed |
| Grok Build | `~/.grok/sessions/*/*/updates.jsonl` (or `$GROK_HOME`) | `turn_completed` usage `outputTokens` (includes reasoning), per model | `apiDurationMs`: time spent in model calls, tools excluded |
| pi / OMP | `~/.pi/agent/sessions/` (or `$PI_CODING_AGENT_DIR`) and `~/.omp/agent/sessions/`, `*.jsonl` | assistant message `usage.output` (includes reasoning) | message start → `completedAt` (OMP) or the entry's own timestamp (pi), both before tools run |
| OpenCode | `~/.local/share/opencode/opencode.db` (or `$XDG_DATA_HOME/opencode`; older versions' `storage/message/*.json` too) | assistant message `tokens.output` + `tokens.reasoning` | message created → stream finished (tool execution excluded) |
| Gemini CLI | `~/.gemini/tmp/*/chats/session-*.jsonl` | message `tokens.output` + `tokens.thoughts` | last prompt or finished tool → reply complete |
| Qwen Code | `~/.qwen/projects/*/chats/*.jsonl` (or `$QWEN_HOME`) | `api_response` event `output_token_count`, plus thoughts where they're counted separately | the event's `duration_ms` |
| Kimi Code | `~/.kimi-code/sessions/**/wire.jsonl` (or `$KIMI_CODE_HOME`) | `usage.record` `output` | request or step start → usage record, before tools run |
| Kilo Code, MiMo Code | `~/.local/share/kilo/kilo*.db`, `~/.local/share/mimocode/mimocode*.db` (or under `$XDG_DATA_HOME`) | like OpenCode | message created → last text finished or tool started |
| Cline | `~/.cline/data/sessions/*/*.messages.json` (or `$CLINE_DIR`) | message `metrics.outputTokens` | previous message (prompt or tool result) → reply complete |
| Goose | `~/.local/share/goose/sessions/sessions.db` (or under `$XDG_DATA_HOME`) | message `usage.outputTokens` | the message's `usage.elapsedMs` |
| Hermes | `~/.hermes/logs/agent.log*` (or `$HERMES_HOME`) | `out=` of each "API call" line | `latency=` of the same line |
| Devin CLI | `~/.local/share/devin/cli/sessions.db` (or under `$XDG_DATA_HOME`) | message `metrics.output_tokens` | the message's `metrics.total_time_ms` |
| Junie | `~/.junie/sessions/*/events.jsonl` (or `$JUNIE_HOME`) | `LlmResponseMetadataEvent` `outputTokens` | the call's `time` |

Not supported, because their local files don't reliably have both the tokens and the time of each response: Cursor, Amp, Factory Droid, Kiro, Crush, Mistral Vibe, Augment, Zed and Copilot Chat in VS Code. OpenClaw has them, but compresses its transcripts with zstd, which macOS can't read without an extra library.

Models are labeled by what actually ran:

- **Codex:** fast mode (`service_tier = "priority"`) is shown separately as "· Fast". Sub-agent sessions inherit their parent session's tier; sessions that never log one use `service_tier` from `~/.codex/config.toml`.
- **Claude Code:** `usage.speed` marks fast mode the same way; the model is the one the API reports for each response.
- **GitHub Copilot:** covers the CLI, which logs the model used for each call; calls through your own API key keep a provider prefix. VS Code's Copilot Chat isn't included, because its local files have no per-response token counts.
- **Grok Build:** labeled by the backend in each turn's usage (e.g. `grok-4.7-build`), with the model you picked (e.g. `grok-4.7`) shown as "requested". Grok logs usage per turn rather than per model call, so a Grok sample is a whole turn: its tokens over its total API time.
- **pi / OMP:** OMP is a fork of pi with the same session format, so one parser reads both into separate sections. Models are labeled `provider/model` (e.g. `zai/gemini-4-argon`), since both tools reach the same model through many providers. Failed calls (rate limits, errors) are skipped.
- **OpenCode:** models from OpenCode's own provider are shown by name; other providers keep a prefix (e.g. `openrouter/claude-sonnet-4-5`), since the same model can run at very different speeds through different providers. A non-default variant is shown like a tier (e.g. "· High").
- **Kilo Code, MiMo Code, Cline, Goose, Hermes:** labeled `provider/model` in the same way, without the prefix for the tool's own provider.
- **Antigravity:** the model you pick is often served by a different backend (e.g. `gemini-3.8-flash-high` by `gemini-3.8-flash-exp-a` or `gemini-3.8-flash-n`, which differ noticeably in speed). Rows show the backend that answered, with "requested …" underneath.

To keep numbers honest:

- Responses under **200 output tokens** are left out of speeds, because for short replies the wait for the first token dominates and the rate reflects latency rather than speed.
- Responses duplicated by resumed or forked sessions are counted once.
- Only the last 24 hours of individual responses are kept. 7 D and 30 D come from daily summaries (a sample of speeds plus response and token counts, per model per day), which are kept for good, even after the tools delete their logs. On first launch Tokometer reads all logs still on disk once, in the background, to fill them in; after that only new log data is read, except after more than 24 hours without Tokometer running, when it reads the logs changed since then to fill the gap.
- The menu bar falls back to an icon after 30 minutes without activity, so it never shows a stale speed. While a pinned model is idle, it shows the latest active one.

The big number on each row is the median of that model's last 5 responses.

Log formats are undocumented and change between tool versions. If a tool stops showing up, please open an issue.

## Development

```bash
swift build                                  # debug build
.build/debug/Tokometer --dump                # scan from scratch and print per-model stats
.build/debug/Tokometer --dump --days 30      # same, over the last 30 days
.build/debug/Tokometer --snapshot out.png    # render the panel to a PNG (--dark, --collapse antigravity)
swift test                                   # parser tests
```

To publish a release (builds locally, tags, pushes, and uploads the zip with `gh`):

```bash
./release.sh 0.1.0
```

State lives in `~/Library/Application Support/Tokometer/`: `cache.json` (scan state, safe to delete) and `history.json` (daily summaries; deleting it loses every day whose logs are gone).

The icon's source is `Resources/icon.svg`; `swift scripts/make-icon.swift` renders it to `Resources/AppIcon.icns` and `docs/icon.png`.

Source layout:

- `Scanner.swift`: incremental JSONL reader plus the Claude Code and Codex parsers
- `Antigravity.swift`: SQLite + minimal protobuf reader for Antigravity
- `OpenCode.swift`: OpenCode SQLite (current and older layouts) and JSON-file reader, also for Kilo Code and MiMo Code
- `Grok.swift`: Grok Build session log reader
- `Pi.swift`: pi and OMP session log reader
- `Copilot.swift`: GitHub Copilot CLI session log reader
- `MoreTools.swift`: Gemini CLI, Qwen Code, Kimi Code, Cline, Goose, Hermes, Devin and Junie; the place to add a tool
- `History.swift`: daily per-model summaries for 7 D / 30 D and the usual-speed baseline
- `Store.swift`: samples, stats, settings
- `App.swift`, `SettingsPage.swift`: menu bar UI and its settings

## License

[MIT](LICENSE)
