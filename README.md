# voice-input-zig

Stream the Zig `realtime-stt` CLI, with live transcript text and per-batch
composer appends. The cell keeps independent takes for each Nodecode session.

## Commands

    /voice-zig start     launch the CLI and begin reading stdout incrementally
    /voice-zig append    append exactly the new transcript batch (alias: poll)
    /voice-zig stop      stop gracefully and append the remainder (end, send)
    /voice-zig cancel    stop and discard unappended text (discard)
    /voice-zig status    state, character counts, redacted argv, and log path
    /voice-zig devices   list FFmpeg DirectShow audio devices
    /voice-zig cli-help  run the wrapped CLI's own --help

**Incremental delivery boundary:** Nodecode performs `:draft` effects only when
the invoking shell's command returns. Its public cell API does not let a worker
thread push composer effects into that shell; `nle:slash` is explicitly
"without a shell" and only returns effects. Therefore this cell:

1. reads stdout character by character and grows a live status row as text
   arrives (short deltas flush when the pipe becomes idle);
2. uses **Alt+V**, bound in this profile's `keybinds.json` to
   `/voice-zig append`, to append each new batch through the normal
   `(:draft TEXT :how :append)` effect. The chord runs around the existing
   draft, so previous prompt text stays intact. **Tab takes the status row only
   when the composer is empty**; with existing text, use Alt+V or the slash
   command. Other profiles can bind any free chord to `/voice-zig append`; and
3. appends the remainder when `/voice-zig stop` returns.

Reattach or relaunch the TUI after editing `keybinds.json`; shells read that file
at launch. On headless surfaces, where `:draft` is unavailable, `append` answers
the new text directly. This is incremental batch append, not an automatic
background push into the composer.

## Settings (`/settings` -> `voice-input-zig`)

| Field | CLI mapping / meaning |
| --- | --- |
| `cli` | Cell-only path to `realtime-stt.exe`; defaults to this project's ReleaseSafe build |
| `device` | `--capture DEVICE`; blank selects file mode instead |
| `input` | Positional raw PCM `FILE`; requires blank `device` |
| `ffmpeg` | `--ffmpeg PATH` for capture |
| `stop-file` | `--stop-file PATH`; blank allocates a unique per-take file (recommended) |
| `sample-rate` | `--sample-rate HZ`, 8000..48000; default 16000 |
| `language` | `--language CODE`; blank omits it |
| `context-bias` | List of terms, each sent as another `--context-bias TERM` |
| `delay` | `--delay MS`; 0 omits it, otherwise 80..1200 by 80, or 2400 |
| `chunk-bytes` | `--chunk-bytes N`; even, 2..16777216; default 3200 |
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

The wrapped CLI must include `--stop-file` support (commit `15a9fa1` or later).
On a normal stop or watchdog expiry, the cell creates the take's control file.
The CLI polls it between chunks, stops FFmpeg, drains buffered PCM, sends
`input_audio.end`, and prints the final delta before exiting. Urgent cancel or
cell shutdown uses Windows `taskkill /T /F` so FFmpeg is not orphaned.
Restarting the cell cancels active takes.

Requires FFmpeg on `PATH` (or set `ffmpeg`), the Zig CLI, and an OpenRouter key
with realtime-alpha access. No API call is made until `/voice-zig start`.

## Verification

The cell was exercised with the real Zig CLI, an endless fake FFmpeg device,
and the project's loopback WebSocket mock: the first append returned `Hel`, a
stop-file stop took about 0.1 s, the remainder was exactly `lo\n`, final text
was `Hello\n`, exit status was 0, and no process or control file leaked. The
CLI's five local integration cases also pass.

A regression check drove the cell's actual `(:draft " dictated" :how :append)`
effect through the gateway JSON serializer and the TUI's effect performer with
`Please review` already in the composer and the caret away from its end. The
result was exactly `Please review dictated`: existing text was preserved and
the dictation went at the end. The saved Alt+V binding also resolves without a
collision. Tab remains empty-composer-only in the TUI by design. No live
OpenRouter credits were used.
