# voice-input-zig

Stream dictation from the bundled Zig `realtime-stt` CLI directly into the
Nodecode TUI prompt. The bottom row shows WebSocket status, not transcript
text. Each session has its own take.

## Dictate

Run `/voice-zig start` in the TUI. New words appear at the end of the draft
without pressing **Alt+V**. Nothing is submitted. Stop capture before sending;
`/voice-zig stop` collects the last words. Cancel discards only text that has
not yet reached the draft.

**Stopping with text already in the prompt:** a bound slash command runs
without replacing the draft. For example, if Alt+Z is free, add this entry
inside `keybinds.json` and reattach or relaunch the TUI:

    "/voice-zig stop": "alt+z"

## Local voice activity detection

Microphone takes use local voice activity detection (VAD) by default. The
microphone stays on and the WebSocket opens immediately. Only detection is
local: retained audio still goes to the transcription service. File input
is unchanged. Rebuild the bundled CLI after updating; if using an older
external CLI, turn off `vad` in `/settings` → `voice-input-zig`.

After `connecting`, the row shows:

- `connected · standby`: waiting for sound; no new audio is being sent.
- `connected · listening`: audio is being streamed (continuous with VAD off).
- `connected · transcribing`: text arrived in the last second. Dots mean text is pending.

After 60 ms above the threshold, the CLI sends up to 200 ms of preceding
sound along with the onset. After 600 ms of quiet it pauses audio transmission
without ending transcription. Speak again to keep adding to the same draft.
Stop when done to collect any remaining words. This does not submit the prompt. Long idle periods may time out; there is no automatic
reconnect. Stop or cancel clears the row; for failures, see `/voice-zig status`.

This is an energy detector, not a speech classifier. Sustained background
noise can trigger it. If it misses quiet speech, try `vad-threshold-db = -50`;
if room noise keeps it open, try `-35`. Changes apply to the next take.

## Bundled CLI

The complete dependency-free Zig project is included in `realtime-stt/`:
its sources, build files, CLI README, and local tests. It was copied from CLI
commit `ed26930`; the original source checkout is not required.

Build it from this cell directory:

    cd realtime-stt
    zig build -Doptimize=ReleaseSafe

The executable is written to `zig-out/bin/realtime-stt` (`.exe` on Windows).
A blank `cli` setting selects that bundled executable; set `cli` to an
explicit path to override it. Build artifacts are ignored by Git, so run the
build after copying or pulling the cell.

Run the local tests with Python 3 available for the integration suite:

    zig build test
    zig build test-integration

## Commands

    /voice-zig start         automatically append new text in this TUI
    /voice-zig start manual  capture without automatic delivery
    /voice-zig append        collect any pending text (alias: poll)
    /voice-zig stop          stop gracefully and append the remainder (end, send)
    /voice-zig cancel        stop and discard unappended text (discard)
    /voice-zig status        state, character counts, redacted argv, and log path
    /voice-zig devices       list FFmpeg DirectShow audio devices
    /voice-zig cli-help      run the wrapped CLI's own --help

The gateway publishes a status update when text is pending. The TUI that
started the take requests just the unseen suffix and applies a normal
`(:draft TEXT :how :append)` effect on the UI thread. Automatic delivery
pauses while a selection, dialog, question or slash command is active, or
while viewing a different session. It does not follow you to another shell.
Use `/voice-zig append` (**Alt+V** in this profile) as a fallback, including
after reattaching. Headless callers collect the text directly with `append`.

## Settings (`/settings` -> `voice-input-zig`)

| Field | CLI mapping / meaning |
| --- | --- |
| `cli` | Blank uses the bundled `realtime-stt/zig-out` build; set an explicit executable path to override |
| `device` | `--capture DEVICE`; blank selects file mode instead |
| `input` | Positional raw PCM `FILE`; requires blank `device` |
| `ffmpeg` | `--ffmpeg PATH` for capture |
| `stop-file` | `--stop-file PATH`; blank allocates a unique per-take file (recommended) |
| `sample-rate` | `--sample-rate HZ`, 8000..48000; default 16000 |
| `language` | `--language CODE`; blank omits it |
| `context-bias` | List of terms, each sent as another `--context-bias TERM` |
| `delay` | `--delay MS`; 0 omits it, otherwise 80..1200 by 80, or 2400 |
| `chunk-bytes` | `--chunk-bytes N`; even, 2..16777216; default 3200 |
| `vad` | Microphone only: `--vad`; default on, turn off for continuous streaming |
| `vad-threshold-db` | `--vad-threshold-db DB`; -90..-1 dBFS, default -42 |
| `realtime` | `--realtime`; file pacing only, invalid with capture |
| `binary` | `--binary`; raw WebSocket binary frames instead of base64 JSON |
| `endpoint` | `--endpoint URL`; blank omits it and uses the CLI default |
| `api-key` | Secret `--api-key KEY`; blank leaves `OPENROUTER_API_KEY` to the CLI environment |
| `verbose` | `--verbose`; CLI diagnostics go to the take's log |
| `max-seconds` | Cell-only auto-stop guard; 0 disables it, otherwise at least 5 seconds |

`api-key` also accepts `$NAME`, `${NAME}`, or a bare environment-variable name.
The status command redacts the key value from argv.

The default device is this machine's Intel microphone alternate name. Use
`/voice-zig devices` to choose another friendly or alternate name.

## Process lifecycle

The bundled CLI includes `--stop-file` support from CLI commit `15a9fa1`.
On a normal stop or watchdog expiry, the cell creates the take's control file.
The CLI polls it between chunks, stops FFmpeg, drains buffered PCM, sends
`input_audio.end`, and prints the final delta before exiting. Urgent cancel or
cell shutdown uses Windows `taskkill /T /F` so FFmpeg is not orphaned.
Restarting the cell cancels active takes.

Requires FFmpeg on `PATH` (or set `ffmpeg`), the Zig CLI, and an OpenRouter key
with realtime-alpha access. No API call is made until `/voice-zig start`.

## Verification

With the cell loaded, run this in the Nodecode image to check the shell hooks
and draft effects without a microphone or API key:

    (load (merge-pathnames "tests/prompt-stream.lisp" (cell-directory "voice-input-zig")))

The test checks that status updates contain no dictated text, a second shell
and an active selection do not consume text, repeated or stale notifications
cannot duplicate it, and a preexisting draft is preserved.

A separate loopback check with the Zig CLI, fake FFmpeg, and the project's
WebSocket mock delivered `Hel` automatically and `lo
` on stop, leaving
`Existing: Hello
` in the editor. A rejected handshake produced `failed`
with the peer's close reason in `/voice-zig status`. No API credits were used.
