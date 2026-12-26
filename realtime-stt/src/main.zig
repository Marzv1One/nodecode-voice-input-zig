const std = @import("std");
const Io = std.Io;
const vad = @import("vad.zig");
const websocket = @import("websocket.zig");
const protocol = @import("protocol.zig");
const capture_mod = @import("capture.zig");

const Allocator = std.mem.Allocator;
const default_endpoint = "wss://openrouter.ai/api/alpha/realtime?model=mistralai%2Fvoxtral-mini-transcribe-realtime-3";

const help_text =
    \\realtime-stt - stream PCM or live microphone audio to OpenRouter's Mistral realtime API
    \\
    \\Usage: realtime-stt [OPTIONS] [FILE]
    \\
    \\File/stdin input is raw signed 16-bit little-endian mono PCM (pcm_s16le).
    \\With --capture, FFmpeg records a Windows DirectShow device and converts it
    \\to that format. Deltas go to stdout; diagnostics go to stderr.
    \\
    \\Options:
    \\  --sample-rate HZ       PCM sample rate, 8000..48000 (default: 16000)
    \\  --language CODE        Optional transcription language hint
    \\  --context-bias TERM    Add a context term; repeat up to 100 times
    \\  --delay MS             Target streaming delay: 80..1200 in steps of 80, or 2400
    \\  --chunk-bytes N        Bytes per audio event, even and >= 2 (default: 3200)
    \\  --capture DEVICE       Capture a DirectShow audio device; cannot use FILE/--realtime
    \\  --vad                  Gate silence locally across pauses (default: off)
    \\  --vad-threshold-db DB  VAD threshold in dBFS, -90..-1 (default: -42)
    \\  --ffmpeg PATH          FFmpeg executable for --capture (default: ffmpeg)
    \\  --stop-file PATH       When PATH appears, stop input and finalize the session
    \\  --realtime             Pace file/stdin input according to its sample rate
    \\  --binary               Send raw binary WebSocket frames instead of base64 JSON
    \\  --endpoint URL         Override the wss:// or ws:// endpoint
    \\  --api-key KEY          Override OPENROUTER_API_KEY (environment is preferred)
    \\  --verbose              Print connection and audio diagnostics to stderr
    \\  -h, --help             Show this help
    \\
    \\During capture, press Ctrl+C once to stop audio and finalize the transcript;
    \\press it again to force exit. List devices with:
    \\  ffmpeg -list_devices true -f dshow -i dummy
    \\
    \\Examples:
    \\  realtime-stt --capture "Microphone" --chunk-bytes 1600 --delay 240
    \\  ffmpeg -i audio.wav -f s16le -ac 1 -ar 16000 - | realtime-stt --realtime
    \\
;

const Options = struct {
    endpoint: []const u8 = default_endpoint,
    api_key: ?[]const u8 = null,
    input_path: ?[]const u8 = null,
    capture_device: ?[]const u8 = null,
    ffmpeg_path: ?[]const u8 = null,
    stop_file: ?[]const u8 = null,
    sample_rate: u32 = 16_000,
    language: ?[]const u8 = null,
    context_bias: [100][]const u8 = undefined,
    context_bias_len: usize = 0,
    delay_ms: ?u32 = null,
    chunk_bytes: usize = 3_200,
    realtime: bool = false,
    vad_enabled: bool = false,
    vad_threshold_db: i32 = -42,
    binary: bool = false,
    verbose: bool = false,

    fn session(self: *const Options) protocol.SessionOptions {
        return .{
            .sample_rate = self.sample_rate,
            .language = self.language,
            .context_bias = self.context_bias[0..self.context_bias_len],
            .target_streaming_delay_ms = self.delay_ms,
        };
    }
};

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        if (err == error.HelpRequested) {
            printHelp(init.io) catch {};
            return;
        }
        if (err != error.RemoteClosed)
            std.debug.print("realtime-stt: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var options = try parseArgs(args);
    try validateOptions(&options);

    const api_key = options.api_key orelse init.environ_map.get("OPENROUTER_API_KEY") orelse {
        std.debug.print("realtime-stt: set OPENROUTER_API_KEY or pass --api-key\n", .{});
        return error.MissingApiKey;
    };
    if (api_key.len == 0) return error.MissingApiKey;

    var capture: ?capture_mod.Capture = null;
    defer if (capture) |*cap| cap.deinit();

    var input_file = Io.File.stdin();
    var close_input = false;
    defer if (close_input) input_file.close(io);
    if (options.capture_device == null) {
        if (options.input_path) |path| {
            if (!std.mem.eql(u8, path, "-")) {
                input_file = try std.Io.Dir.cwd().openFile(io, path, .{});
                close_input = true;
            }
        }
    }

    var http_client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer http_client.deinit();
    try http_client.initDefaultProxies(arena, init.environ_map);

    if (options.verbose)
        std.debug.print("realtime-stt: connecting to {s}\n", .{options.endpoint});
    var socket = try websocket.Client.connect(allocator, io, &http_client, options.endpoint, api_key);
    defer socket.deinit();

    try waitForSessionEvent(&socket, allocator, "session.created");
    const update = try protocol.sessionUpdate(allocator, options.session());
    defer allocator.free(update);
    try socket.sendText(update);
    try waitForSessionEvent(&socket, allocator, "session.updated");

    if (options.capture_device) |device| {
        const ffmpeg_path = options.ffmpeg_path orelse "ffmpeg";
        capture = try capture_mod.Capture.start(allocator, io, .{
            .device = device,
            .ffmpeg_path = ffmpeg_path,
            .sample_rate = options.sample_rate,
            .verbose = options.verbose,
        });
        if (capture) |*cap| {
            try cap.activate();
            input_file = cap.stdout();
        }
        if (options.verbose)
            std.debug.print("realtime-stt: capturing '{s}' with {s}\n", .{ device, ffmpeg_path });
    }

    var input_buffer: [16 * 1024]u8 = undefined;
    var input_file_reader = input_file.readerStreaming(io, &input_buffer);
    const input_reader = &input_file_reader.interface;

    // Stop-file clients use this handshake marker without enabling verbose logging.
    if (options.verbose or options.stop_file != null)
        std.debug.print("realtime-stt: session ready; streaming PCM\n", .{});

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer = Io.File.Writer.initStreaming(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    var sender = Sender{
        .socket = &socket,
        .input = input_reader,
        .allocator = allocator,
        .io = io,
        .options = &options,
        .capture = if (capture) |*cap| cap else null,
    };
    const sender_thread = try std.Thread.spawn(.{}, Sender.threadMain, .{&sender});

    const receive_result = receiveLoop(&socket, allocator, stdout, &options, &sender.ending);
    if (receive_result) |_| {
        sender_thread.join();
        if (sender.failure) |err| return err;
        if (capture) |*cap| try finishCapture(cap);
        if (options.verbose)
            std.debug.print("realtime-stt: sent {d} PCM bytes\n", .{sender.bytes_sent});
        try socket.sendClose("");
    } else |err| {
        // Capture has a finite owner to clean up, unlike an endless stdin.
        // Terminate FFmpeg first so its pipe reaches EOF and the sender joins.
        if (capture) |*cap| cap.requestStop();
        socket.abort();
        if (capture != null or sender.done.load(.acquire)) {
            sender_thread.join();
            if (capture) |*cap| {
                _ = cap.wait() catch {};
            }
            // Do not mask an early terminal event with an abort-induced write error.
            if (err == error.PrematureTranscriptionDone) return err;
            if (sender.failure) |sender_err| return sender_err;
            return err;
        }
        // A process exit is intentional here: a sender blocked on an endless
        // stdin cannot be joined safely, and detached cleanup would race it.
        sender_thread.detach();
        std.debug.print("realtime-stt: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    }
}

fn finishCapture(capture: *capture_mod.Capture) !void {
    const term = try capture.wait();
    if (capture.stopRequested() or term.success()) return;
    switch (term) {
        .exited => |code| std.debug.print("realtime-stt: FFmpeg exited with code {d}\n", .{code}),
        else => std.debug.print("realtime-stt: FFmpeg terminated unexpectedly\n", .{}),
    }
    return error.CaptureFailed;
}

const Sender = struct {
    socket: *websocket.Client,
    input: *Io.Reader,
    allocator: Allocator,
    io: Io,
    options: *const Options,
    capture: ?*capture_mod.Capture = null,
    ending: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    bytes_sent: u64 = 0,

    fn threadMain(self: *Sender) void {
        self.run() catch |err| {
            self.failure = err;
            self.socket.abort();
        };
        self.done.store(true, .release);
    }

    fn sendPcm(self: *Sender, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        if (self.options.binary) {
            try self.socket.sendBinary(chunk);
        } else {
            const event = try protocol.audioAppend(self.allocator, chunk);
            defer self.allocator.free(event);
            try self.socket.sendText(event);
        }
        self.bytes_sent += chunk.len;
    }

    fn reportVad(self: *Sender, active: bool) void {
        if (self.options.verbose or self.options.stop_file != null)
            std.debug.print("realtime-stt: vad {s}\n", .{if (active) "listening" else "standby"});
    }

    fn run(self: *Sender) !void {
        const pcm = try self.allocator.alloc(u8, self.options.chunk_bytes);
        defer self.allocator.free(pcm);
        var stop_seen = false;
        var pending: usize = 0;
        var frame: [vad.max_frame_bytes]u8 = undefined;
        var gate = if (self.options.vad_enabled)
            vad.Gate.init(self.options.sample_rate, self.options.vad_threshold_db)
        else
            null;
        const input = if (gate) |*g| frame[0..g.frame_bytes] else pcm;
        if (gate != null) self.reportVad(false);

        while (true) {
            if (!stop_seen) {
                if (self.options.stop_file) |path| {
                    if (try stopFileRequested(self.io, path)) {
                        stop_seen = true;
                        if (self.capture) |cap| {
                            // Terminate the device, then keep reading until EOF
                            // so buffered PCM and the final transcript survive.
                            cap.requestStop();
                        } else {
                            break;
                        }
                    }
                }
            }
            const count = try self.input.readSliceShort(input);
            if (count == 0) break;
            const chunk = input[0..count];
            if (chunk.len % 2 != 0) return error.OddPcmByteCount;

            if (gate) |*g| {
                const was_active = g.active;
                var kept = g.push(chunk);
                if (!was_active and g.active) self.reportVad(true);
                // Repack retained frames into the configured WebSocket chunks.
                while (kept.len > 0) {
                    const n = @min(kept.len, pcm.len - pending);
                    @memcpy(pcm[pending..][0..n], kept[0..n]);
                    kept = kept[n..];
                    pending += n;
                    if (pending == pcm.len) {
                        try self.sendPcm(pcm);
                        pending = 0;
                    }
                }
                if (was_active and !g.active) {
                    try self.sendPcm(pcm[0..pending]);
                    pending = 0;
                    // Drain our partial chunk only. On OpenRouter, input_audio.flush
                    // can produce transcription.done and end the whole take.
                    self.reportVad(false);
                }
            } else {
                try self.sendPcm(chunk);
            }

            if (self.options.realtime) {
                const numerator = @as(i64, @intCast(chunk.len)) * 1_000_000;
                const denominator = @as(i64, self.options.sample_rate) * 2;
                const microseconds = @divTrunc(numerator, denominator);
                if (microseconds > 0)
                    try Io.sleep(self.io, Io.Duration.fromMicroseconds(microseconds), .real);
            }
        }
        try self.sendPcm(pcm[0..pending]);
        // Publish before sending: the receiver can see done before sendText returns.
        self.ending.store(true, .release);
        try self.socket.sendText(protocol.input_audio_end);
    }
};

fn readRequiredMessage(socket: *websocket.Client, allocator: Allocator) !websocket.Message {
    if (try socket.readMessage(allocator)) |message| return message;
    if (socket.peerClose()) |close| {
        if (close.code == 1005) {
            std.debug.print("realtime-stt: server closed the WebSocket without a status code\n", .{});
        } else if (close.reason.len == 0) {
            std.debug.print("realtime-stt: server closed the WebSocket with code {d}\n", .{close.code});
        } else {
            std.debug.print("realtime-stt: server closed the WebSocket with code {d}: {s}\n", .{ close.code, close.reason });
        }
        return error.RemoteClosed;
    }
    return error.UnexpectedEndOfStream;
}

fn waitForSessionEvent(socket: *websocket.Client, allocator: Allocator, expected: []const u8) !void {
    while (true) {
        var message = try readRequiredMessage(socket, allocator);
        defer message.deinit();
        if (message.opcode != .text) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, message.data, .{});
        defer parsed.deinit();
        const kind = try protocol.eventType(parsed.value);
        if (std.mem.eql(u8, kind, "error")) return failRemote(allocator, parsed.value);
        if (std.mem.eql(u8, kind, expected)) return;
    }
}

fn receiveLoop(
    socket: *websocket.Client,
    allocator: Allocator,
    stdout: *Io.Writer,
    options: *const Options,
    ending: *const std.atomic.Value(bool),
) !void {
    const verbose = options.verbose;
    var have_text = false;
    while (true) {
        var message = try readRequiredMessage(socket, allocator);
        defer message.deinit();
        if (message.opcode != .text) return error.BinaryServerEvent;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, message.data, .{});
        defer parsed.deinit();
        const kind = try protocol.eventType(parsed.value);

        if (std.mem.eql(u8, kind, "transcription.text.delta")) {
            const text = protocol.stringField(parsed.value, "text") orelse
                protocol.stringField(parsed.value, "delta") orelse
                return error.InvalidTranscriptionDelta;
            if (text.len != 0) have_text = true;
            try stdout.writeAll(text);
            try stdout.flush();
        } else if (std.mem.eql(u8, kind, "transcription.done")) {
            // Joining a still-live sender here would leave capture running with
            // nobody reading transcripts. Use the normal error cleanup instead.
            if (!ending.load(.acquire)) return error.PrematureTranscriptionDone;
            // done repeats the complete transcript. Deltas have already been
            // printed, so only terminate the output line here.
            if (have_text or !options.vad_enabled) try stdout.writeByte('\n');
            try stdout.flush();
            if (verbose) {
                if (protocol.objectField(parsed.value, "usage")) |usage| {
                    const encoded = try protocol.writeJson(allocator, usage);
                    defer allocator.free(encoded);
                    std.debug.print("realtime-stt: usage {s}\n", .{encoded});
                }
            }
            return;
        } else if (std.mem.eql(u8, kind, "error")) {
            return failRemote(allocator, parsed.value);
        } else if (verbose and
            (std.mem.eql(u8, kind, "transcription.segment") or
                std.mem.eql(u8, kind, "transcription.language")))
        {
            std.debug.print("realtime-stt: event {s}\n", .{kind});
        }
    }
}

fn failRemote(allocator: Allocator, value: std.json.Value) error{RemoteError} {
    const detail = protocol.objectField(value, "error") orelse value;
    if (protocol.stringField(detail, "code")) |code|
        std.debug.print("realtime-stt: server error code: {s}\n", .{code});
    if (protocol.stringField(detail, "message")) |message| {
        std.debug.print("realtime-stt: server error: {s}\n", .{message});
    } else if (protocol.objectField(detail, "message")) |message| {
        const encoded = protocol.writeJson(allocator, message) catch {
            std.debug.print("realtime-stt: server error (unprintable message)\n", .{});
            return error.RemoteError;
        };
        defer allocator.free(encoded);
        std.debug.print("realtime-stt: server error: {s}\n", .{encoded});
    } else {
        std.debug.print("realtime-stt: server error\n", .{});
    }
    return error.RemoteError;
}

fn validateOptions(options: *const Options) !void {
    try options.session().validate();
    if (options.vad_threshold_db < -90 or options.vad_threshold_db > -1) return error.InvalidVadThreshold;
    if (options.chunk_bytes < 2 or options.chunk_bytes % 2 != 0 or options.chunk_bytes > 16 * 1024 * 1024)
        return error.InvalidChunkSize;
    if (options.capture_device) |device| {
        if (device.len == 0) return error.InvalidCaptureDevice;
        if (options.input_path != null) return error.CaptureWithInput;
        if (options.realtime) return error.CaptureWithRealtime;
    }
    if (options.ffmpeg_path) |path| {
        if (path.len == 0) return error.InvalidFfmpegPath;
        if (options.capture_device == null) return error.FfmpegRequiresCapture;
    }
    if (options.stop_file) |path| {
        if (path.len == 0) return error.InvalidStopFile;
    }
}

fn stopFileRequested(io: Io, path: []const u8) !bool {
    (if (std.fs.path.isAbsolute(path))
        Io.Dir.accessAbsolute(io, path, .{})
    else
        Io.Dir.cwd().access(io, path, .{})) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn optionValue(
    args: []const [:0]const u8,
    index: *usize,
    name: []const u8,
) !?[]const u8 {
    const arg: []const u8 = args[index.*];
    if (std.mem.eql(u8, arg, name)) {
        if (index.* + 1 >= args.len) return error.MissingOptionValue;
        index.* += 1;
        return args[index.*];
    }
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=')
        return arg[name.len + 1 ..];
    return null;
}

fn parseArgs(args: []const [:0]const u8) !Options {
    var options = Options{};
    var index: usize = 1;
    var positional_only = false;
    while (index < args.len) : (index += 1) {
        const arg: []const u8 = args[index];
        if (!positional_only and std.mem.eql(u8, arg, "--")) {
            positional_only = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")))
            return error.HelpRequested;
        if (!positional_only and std.mem.eql(u8, arg, "--realtime")) {
            options.realtime = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--vad")) {
            options.vad_enabled = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--binary")) {
            options.binary = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
            continue;
        }
        if (!positional_only) {
            if (try optionValue(args, &index, "--endpoint")) |value| {
                options.endpoint = value;
                continue;
            }
            if (try optionValue(args, &index, "--api-key")) |value| {
                options.api_key = value;
                continue;
            }
            if (try optionValue(args, &index, "--capture")) |value| {
                options.capture_device = value;
                continue;
            }
            if (try optionValue(args, &index, "--ffmpeg")) |value| {
                options.ffmpeg_path = value;
                continue;
            }
            if (try optionValue(args, &index, "--stop-file")) |value| {
                options.stop_file = value;
                continue;
            }
            if (try optionValue(args, &index, "--sample-rate")) |value| {
                options.sample_rate = std.fmt.parseInt(u32, value, 10) catch return error.InvalidSampleRate;
                continue;
            }
            if (try optionValue(args, &index, "--language")) |value| {
                options.language = value;
                continue;
            }
            if (try optionValue(args, &index, "--context-bias")) |value| {
                if (options.context_bias_len == options.context_bias.len)
                    return error.TooManyContextBiasTerms;
                options.context_bias[options.context_bias_len] = value;
                options.context_bias_len += 1;
                continue;
            }
            if (try optionValue(args, &index, "--vad-threshold-db")) |value| {
                options.vad_threshold_db = std.fmt.parseInt(i32, value, 10) catch return error.InvalidVadThreshold;
                continue;
            }
            if (try optionValue(args, &index, "--delay")) |value| {
                options.delay_ms = std.fmt.parseInt(u32, value, 10) catch return error.InvalidStreamingDelay;
                continue;
            }
            if (try optionValue(args, &index, "--chunk-bytes")) |value| {
                options.chunk_bytes = std.fmt.parseInt(usize, value, 10) catch return error.InvalidChunkSize;
                continue;
            }
            if (arg.len > 1 and arg[0] == '-') return error.UnknownOption;
        }
        if (options.input_path != null) return error.TooManyInputFiles;
        options.input_path = arg;
    }
    return options;
}

fn printHelp(io: Io) !void {
    try Io.File.stdout().writeStreamingAll(io, help_text);
}

test "argument parser accepts repeated context bias and attached values" {
    const args = [_][:0]const u8{
        "realtime-stt",
        "--sample-rate=24000",
        "--context-bias",
        "Zig",
        "--context-bias=OpenRouter",
        "--realtime",
        "audio.pcm",
    };
    const options = try parseArgs(&args);
    try std.testing.expectEqual(@as(u32, 24_000), options.sample_rate);
    try std.testing.expectEqual(@as(usize, 2), options.context_bias_len);
    try std.testing.expectEqualStrings("OpenRouter", options.context_bias[1]);
    try std.testing.expect(options.realtime);
    try std.testing.expectEqualStrings("audio.pcm", options.input_path.?);
}

test "capture arguments parse and reject file input or artificial pacing" {
    const args = [_][:0]const u8{
        "realtime-stt",
        "--capture",
        "Fake Microphone",
        "--ffmpeg=ffmpeg-test",
        "--stop-file",
        "take.stop",
        "--chunk-bytes",
        "1600",
    };
    const options = try parseArgs(&args);
    try validateOptions(&options);
    try std.testing.expectEqualStrings("Fake Microphone", options.capture_device.?);
    try std.testing.expectEqualStrings("ffmpeg-test", options.ffmpeg_path.?);
    try std.testing.expectEqualStrings("take.stop", options.stop_file.?);
    try std.testing.expectEqual(@as(usize, 1600), options.chunk_bytes);

    const with_file = [_][:0]const u8{ "realtime-stt", "--capture", "Microphone", "audio.pcm" };
    const file_options = try parseArgs(&with_file);
    try std.testing.expectError(error.CaptureWithInput, validateOptions(&file_options));

    const with_pacing = [_][:0]const u8{ "realtime-stt", "--capture", "Microphone", "--realtime" };
    const pacing_options = try parseArgs(&with_pacing);
    try std.testing.expectError(error.CaptureWithRealtime, validateOptions(&pacing_options));

    const stray_ffmpeg = [_][:0]const u8{ "realtime-stt", "--ffmpeg", "ffmpeg-test" };
    const stray_options = try parseArgs(&stray_ffmpeg);
    try std.testing.expectError(error.FfmpegRequiresCapture, validateOptions(&stray_options));
}

test "VAD is opt-in and rejects invalid dBFS thresholds" {
    try std.testing.expect(!(try parseArgs(&.{"realtime-stt"})).vad_enabled);
    const options = try parseArgs(&.{ "realtime-stt", "--vad", "--vad-threshold-db=-54" });
    try validateOptions(&options);
    try std.testing.expect(options.vad_enabled);
    try std.testing.expectEqual(-54, options.vad_threshold_db);
    for ([_][:0]const u8{ "-91", "0", "2" }) |value| {
        const bad = try parseArgs(&.{ "realtime-stt", "--vad-threshold-db", value });
        try std.testing.expectError(error.InvalidVadThreshold, validateOptions(&bad));
    }
}

test "argument parser rejects unknown options and odd chunks" {
    const unknown = [_][:0]const u8{ "realtime-stt", "--wat" };
    try std.testing.expectError(error.UnknownOption, parseArgs(&unknown));
    const odd = [_][:0]const u8{ "realtime-stt", "--chunk-bytes", "3" };
    const options = try parseArgs(&odd);
    try std.testing.expectError(error.InvalidChunkSize, validateOptions(&options));

    const stdin_arg = [_][:0]const u8{ "realtime-stt", "-" };
    const stdin_options = try parseArgs(&stdin_arg);
    try std.testing.expectEqualStrings("-", stdin_options.input_path.?);
}
