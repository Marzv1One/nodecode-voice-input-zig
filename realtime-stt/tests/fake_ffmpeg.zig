const std = @import("std");
const Io = std.Io;

/// Integration-test stand-in for FFmpeg. It validates the important capture
/// arguments, then emits deterministic PCM once or until Windows interrupts it.
pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("fake-ffmpeg: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var have_device = false;
    var have_rate = false;
    var have_mono = false;
    var have_output = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "audio=Fake Microphone")) have_device = true;
        if (std.mem.eql(u8, arg, "16000")) have_rate = true;
        if (std.mem.eql(u8, arg, "pcm_s16le")) have_mono = true;
        if (std.mem.eql(u8, arg, "pipe:1")) have_output = true;
    }
    if (!have_device or !have_rate or !have_mono or !have_output)
        return error.UnexpectedArguments;

    var pcm: [4096]u8 = undefined;
    for (&pcm, 0..) |*byte, index| byte.* = @truncate(index);
    const once = init.environ_map.get("FAKE_FFMPEG_ONCE") != null;
    while (true) {
        try Io.File.stdout().writeStreamingAll(init.io, &pcm);
        if (once) return;
        try Io.sleep(init.io, Io.Duration.fromMicroseconds(20_000), .real);
    }
}
