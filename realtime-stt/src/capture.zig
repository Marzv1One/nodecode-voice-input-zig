const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const windows = std.os.windows;

const ctrl_c_event: windows.DWORD = 0;
const ctrl_break_event: windows.DWORD = 1;
const ctrl_close_event: windows.DWORD = 2;

const ConsoleHandler = *const fn (windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleCtrlHandler(?ConsoleHandler, windows.BOOL) callconv(.winapi) windows.BOOL;
extern "kernel32" fn TerminateProcess(windows.HANDLE, windows.UINT) callconv(.winapi) windows.BOOL;

// The console handler runs on its own Windows thread. This mutex protects both
// the active pointer and the child handle until the handler is unregistered.
var console_mutex: windows.SRWLOCK = windows.SRWLOCK_INIT;
var active_capture: ?*Capture = null;

fn lockConsole() void {
    if (comptime builtin.os.tag == .windows) {
        windows.ntdll.RtlAcquireSRWLockExclusive(&console_mutex);
    } else {
        unreachable;
    }
}

fn unlockConsole() void {
    if (comptime builtin.os.tag == .windows) {
        windows.ntdll.RtlReleaseSRWLockExclusive(&console_mutex);
    } else {
        unreachable;
    }
}

pub const Options = struct {
    device: []const u8,
    ffmpeg_path: []const u8,
    sample_rate: u32,
    verbose: bool,
};

pub const Capture = struct {
    io: Io,
    child: ?std.process.Child,
    stop_requested: std.atomic.Value(bool) = .init(false),
    term: ?std.process.Child.Term = null,

    pub fn start(allocator: Allocator, io: Io, options: Options) !Capture {
        if (comptime builtin.os.tag != .windows) return error.CaptureUnsupported;

        const input = try std.fmt.allocPrint(allocator, "audio={s}", .{options.device});
        defer allocator.free(input);
        const sample_rate = try std.fmt.allocPrint(allocator, "{d}", .{options.sample_rate});
        defer allocator.free(sample_rate);

        // DirectShow timestamps and blocks the device clock. No -re or
        // client-side sleeping is wanted: either would add capture latency.
        const argv = [_][]const u8{
            options.ffmpeg_path,
            "-hide_banner",
            "-nostdin",
            "-loglevel",
            if (options.verbose) "info" else "warning",
            "-f",
            "dshow",
            "-audio_buffer_size",
            "50",
            "-i",
            input,
            "-map",
            "0:a:0",
            "-vn",
            "-ac",
            "1",
            "-ar",
            sample_rate,
            "-c:a",
            "pcm_s16le",
            "-f",
            "s16le",
            "pipe:1",
        };
        const child = try std.process.spawn(io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        return .{ .io = io, .child = child };
    }

    pub fn stdout(self: *Capture) Io.File {
        return self.child.?.stdout.?;
    }

    pub fn activate(self: *Capture) !void {
        if (comptime builtin.os.tag != .windows) return error.CaptureUnsupported;

        lockConsole();
        defer unlockConsole();
        if (active_capture != null) return error.CaptureAlreadyActive;
        active_capture = self;
        if (!(SetConsoleCtrlHandler(consoleHandler, .TRUE)).toBool()) {
            active_capture = null;
            return error.ConsoleHandlerFailed;
        }
    }

    /// Terminate without waiting or closing handles. The main thread joins the
    /// sender after stdout reaches EOF, then wait() exclusively reaps FFmpeg.
    pub fn requestStop(self: *Capture) void {
        self.stop_requested.store(true, .release);
        lockConsole();
        defer unlockConsole();
        self.terminateLocked();
    }

    pub fn stopRequested(self: *const Capture) bool {
        return self.stop_requested.load(.acquire);
    }

    /// Unregister the console handler and reap FFmpeg. Call only after the
    /// sender has been joined (or was never spawned).
    pub fn wait(self: *Capture) !std.process.Child.Term {
        lockConsole();
        defer unlockConsole();
        self.deactivateLocked();
        if (self.term) |term| return term;
        if (self.child) |*child| {
            if (child.id != null) self.term = try child.wait(self.io);
        }
        return self.term orelse error.CaptureNotRunning;
    }

    /// Emergency cleanup for errors before wait(), always after sender join.
    pub fn deinit(self: *Capture) void {
        lockConsole();
        defer unlockConsole();
        self.deactivateLocked();
        if (self.child) |*child| {
            if (child.id != null) child.kill(self.io);
        }
    }

    fn terminateLocked(self: *Capture) void {
        if (self.child) |*child| {
            if (child.id) |handle| {
                if (comptime builtin.os.tag == .windows) {
                    _ = TerminateProcess(handle, 1);
                } else {
                    _ = std.posix.system.kill(handle, std.posix.SIG.TERM);
                }
            }
        }
    }

    fn deactivateLocked(self: *Capture) void {
        if (active_capture != self) return;
        active_capture = null;
        if (comptime builtin.os.tag == .windows) {
            _ = SetConsoleCtrlHandler(consoleHandler, .FALSE);
        }
    }
};

fn consoleHandler(event: windows.DWORD) callconv(.winapi) windows.BOOL {
    if (event != ctrl_c_event and event != ctrl_break_event and event != ctrl_close_event)
        return .FALSE;

    lockConsole();
    defer unlockConsole();
    const capture = active_capture orelse return .FALSE;

    // First Ctrl+C/Ctrl+Break finalizes the transcript. A second one retains
    // Windows' default behavior so the operator can always force an exit.
    if (capture.stop_requested.swap(true, .acq_rel)) return .FALSE;
    capture.terminateLocked();
    return .TRUE;
}
