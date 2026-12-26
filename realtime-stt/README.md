# realtime-stt

A small, dependency-free Zig client for OpenRouter's **Mistral realtime
transcription** WebSocket API. It reads raw mono PCM or captures a Windows
microphone through FFmpeg, sends audio while receiving events, and writes
transcription deltas to stdout as they arrive.

The wire protocol is Mistral's native `mistral_stt` event protocol, **not** the
OpenAI Realtime event schema. `mistral_stt` is not sent as a WebSocket
subprotocol header.

## Requirements

- Zig **0.17.1** (the version used by this project)
- FFmpeg with DirectShow support for `--capture` (Windows only; not needed for file/stdin input)
- An OpenRouter API key from a workspace enabled for the realtime alpha
- Access through OpenRouter's global data region. Regional hostnames can fail
  before the WebSocket upgrade with HTTP 403; EU in-region routing and ZDR
  endpoints are not supported for this model.

The default model endpoint is:

```text
wss://openrouter.ai/api/alpha/realtime?model=mistralai%2Fvoxtral-mini-transcribe-realtime-3
```

The request uses `Authorization: Bearer $OPENROUTER_API_KEY`. The model is
served by Mistral and is billed per transcribed audio duration, rounded up to
whole seconds (listed at $0.008/minute when this client was written).

## Build

```sh
zig build -Doptimize=ReleaseSafe
```

The executable is written to `zig-out/bin/realtime-stt` (with `.exe` on
Windows). There are no third-party Zig package dependencies.

## Usage

Set the key in the environment rather than putting it in a shared command line:

```sh
export OPENROUTER_API_KEY='your-key'
```

File and stdin input must be **raw signed 16-bit little-endian mono PCM**
(`pcm_s16le`), not a WAV container. For example, convert a file with ffmpeg and
stream it:

```sh
ffmpeg -i audio.wav -f s16le -acodec pcm_s16le -ac 1 -ar 16000 - \
  | ./zig-out/bin/realtime-stt --realtime
```

On Windows, run the same pipeline with `zig-out\bin\realtime-stt.exe` (or the
forward-slash path from Git Bash). Omit `--realtime` to send a file as quickly
as the transport allows; use it to pace a prerecorded file approximately in
real time. Another capture program can also write the same raw format to stdin.

### Live microphone (Windows)

List the exact DirectShow device names, then pass one to `--capture`:

```sh
ffmpeg -list_devices true -f dshow -i dummy
./zig-out/bin/realtime-stt.exe --capture "Microphone" --chunk-bytes 1600 --delay 240
```

The client starts FFmpeg after the WebSocket session is configured. FFmpeg
captures the named audio device with a 50 ms device buffer and converts it to
mono `pcm_s16le` at `--sample-rate`; no shell pipeline or `--realtime` pacing is
needed. The default 3200-byte chunk is 100 ms at 16 kHz, while 1600 bytes is
50 ms. Transcription deltas are printed and flushed while you keep speaking.
Use `--ffmpeg PATH` if FFmpeg is not on `PATH`.

Press **Ctrl+C once** to stop capture, send `input_audio.end`, and wait for the
final `transcription.done`. Press it again to force exit. A wrapper can instead
pass `--stop-file PATH` and create that file for the same graceful shutdown;
the sender polls between chunks and drains buffered capture. DirectShow capture is
currently Windows-only; on other systems, pipe FFmpeg's raw PCM output into the
client's stdin as shown above.

For more predictable Ctrl+C handling in Windows PowerShell, avoid the native
pipeline and run conversion and transcription as separate commands:

```powershell
ffmpeg -y -i audio.wav -f s16le -acodec pcm_s16le -ac 1 -ar 16000 audio.pcm
.\zig-out\bin\realtime-stt.exe --realtime --sample-rate 16000 audio.pcm
```

FFmpeg can finalize its output after Ctrl+C, and PowerShell native-pipeline
cancellation has known edge cases (PowerShell/PowerShell#20956). Separate
commands make it clear which process is being interrupted. For a prerecorded
file, omit `--realtime` from the second command to send without real-time pacing.

To read a raw PCM file directly:

```sh
./zig-out/bin/realtime-stt --sample-rate 16000 audio.pcm
```

Transcript deltas go to **stdout** and are flushed individually. Diagnostics
and server errors go to **stderr**, so stdout can be redirected or piped. The
final `transcription.done` event terminates the line but its repeated full
transcript is not printed a second time.

### Local voice activity detection (optional)

```sh
./zig-out/bin/realtime-stt.exe --capture "Microphone" --vad --vad-threshold-db -42
```

`--vad` works on capture, file and stdin. The socket opens as usual, but
an energy gate checks approximately 20 ms frames locally before transmission.
Three consecutive frames at or above the RMS threshold (after removing DC)
open the gate, including up to 200 ms of preceding audio. Thirty consecutive
quiet frames close it. The client sends that trailing audio, including any
partial chunk, but not `input_audio.flush`: that can end transcription on
OpenRouter. More speech resumes the same stream. Only Stop or EOF sends
`input_audio.end`. An unexpected `transcription.done` before then stops
capture with `PrematureTranscriptionDone` instead of leaving the mic running. A VAD take without transcript deltas writes no newline.
With `--verbose` or `--stop-file`, stderr reports `realtime-stt: vad standby`
and `realtime-stt: vad listening` on state changes.

More negative thresholds detect quieter sounds. Loud noise can also open the
gate. This is not offline transcription, and long silences may time out.

### Options

| Option | Meaning |
| --- | --- |
| `--sample-rate HZ` | Input rate, 8000–48000 Hz; default 16000 |
| `--language CODE` | Optional language hint |
| `--context-bias TERM` | Context term; repeat up to 100 times, 200 Unicode codepoints each |
| `--delay MS` | `80..1200` in steps of 80, or `2400` |
| `--chunk-bytes N` | Even PCM bytes per audio event, at least 2; default 3200 |
| `--capture DEVICE` | Capture a Windows DirectShow audio device through FFmpeg; excludes FILE and `--realtime` |
| `--ffmpeg PATH` | FFmpeg executable used by `--capture`; default `ffmpeg` |
| `--stop-file PATH` | When the file appears, stop input, drain capture, and finalize the WebSocket session; intended for wrappers |
| `--vad` | Gate silence locally across pauses; off by default |
| `--vad-threshold-db DB` | Integer RMS threshold in dBFS, -90..-1; default -42 |
| `--realtime` | Pace file/stdin input using the selected sample rate |
| `--binary` | Send raw binary frames instead of base64 `input_audio.append` JSON |
| `--endpoint URL` | Override the endpoint (also useful for a local `ws://` mock) |
| `--api-key KEY` | Override the environment key; environment is preferred |
| `--verbose` | Show connection, event, usage, and byte-count diagnostics on stderr |
| `-h`, `--help` | Show help |

The sample rate is declared in `session.update` before any audio is sent and
cannot be changed after audio starts. Settings are nested under the event's
`session` object, as required by Mistral's native protocol. The client waits for
`session.created`, sends one `session.update`, and waits for `session.updated`
before streaming.
It finishes with `input_audio.end`. It also implements masked client frames,
fragmented server messages, ping/pong, and close frames.

This model is transcription-only: the client does not send tools, request
responses, or use diarization/speaker references. OpenRouter does not provide
keepalives on this protocol. There is no automatic reconnect. Built-in device
capture currently targets Windows DirectShow; other capture sources can supply
raw PCM on stdin.

## Tests

```sh
zig build test             # unit tests
zig build test-integration # local mock WebSocket, no API key or credits
```

The integration test starts a loopback server, checks the HTTP upgrade and
masked audio frames, decodes both base64 JSON and binary audio, exercises a
fragmented delta with an interleaved ping, and verifies exact stdout and PCM
bytes. VAD cases check silent input, two utterances, retained audio, status
transitions and transcript continuity across pauses on both transports.
On Windows a fake FFmpeg executable tests capture arguments and PCM, final
transcript delivery after Ctrl+Break or a stop file, and capture shutdown
on premature `transcription.done`. It does **not** test the live
OpenRouter service or a physical microphone; use a short live capture and your
own key for that final check.
