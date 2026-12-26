//! Local energy gate for mono s16le PCM. All timing is in audio frames,
//! independent of the transport chunk size and wall-clock input pacing.
const std = @import("std");

const frames_per_second = 50;
const onset_frames = 3;
const history_frames = 10 + onset_frames;
const release_frames = 30;
pub const max_frame_bytes = 48_000 / frames_per_second * 2;

pub const Gate = struct {
    frame_bytes: usize,
    threshold_power: f64,
    history: [history_frames * max_frame_bytes]u8 = undefined,
    used: usize = 0,
    consecutive: usize = 0,
    active: bool = false,

    pub fn init(rate: u32, threshold_db: i32) Gate {
        return .{
            .frame_bytes = (rate / frames_per_second) * 2,
            .threshold_power = 32768.0 * 32768.0 * std.math.pow(f64, 10, @as(f64, @floatFromInt(threshold_db)) / 10),
        };
    }

    // Compare mean-square AC amplitude to the dBFS threshold. Removing
    // the frame mean prevents a constant microphone offset opening the gate.
    fn aboveThreshold(self: *const Gate, pcm: []const u8) bool {
        var sum: i64 = 0;
        var squares: i64 = 0;
        var i: usize = 0;
        while (i < pcm.len) : (i += 2) {
            const sample: i64 = std.mem.readInt(i16, pcm[i..][0..2], .little);
            sum += sample;
            squares += sample * sample;
        }
        const n: i64 = @intCast(pcm.len / 2);
        return @as(f64, @floatFromInt(n * squares - sum * sum)) >=
            self.threshold_power * @as(f64, @floatFromInt(n * n));
    }

    /// Return PCM to transmit, valid until the next call. An opening frame
    /// includes the buffered onset; a closing frame still belongs to speech.
    pub fn push(self: *Gate, frame: []const u8) []const u8 {
        // Only EOF can yield a partial frame. Preserve an active word's tail.
        if (frame.len < self.frame_bytes) return if (self.active) frame else "";
        std.debug.assert(frame.len == self.frame_bytes);
        const loud = self.aboveThreshold(frame);
        if (self.active) {
            self.consecutive = if (loud) 0 else self.consecutive + 1;
            if (self.consecutive == release_frames) {
                self.active = false;
                self.consecutive = 0;
            }
            return frame;
        }

        if (self.used == history_frames * frame.len) {
            std.mem.copyForwards(u8, self.history[0..], self.history[frame.len..self.used]);
            self.used -= frame.len;
        }
        @memcpy(self.history[self.used..][0..frame.len], frame);
        self.used += frame.len;
        self.consecutive = if (loud) self.consecutive + 1 else 0;
        if (self.consecutive < onset_frames) return "";

        self.active = true;
        self.consecutive = 0;
        const onset = self.history[0..self.used];
        self.used = 0;
        return onset;
    }
};

fn repeated(comptime bytes: []const u8, comptime count: usize) [bytes.len * count]u8 {
    var result: [bytes.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(result[i * bytes.len ..][0..bytes.len], bytes);
    return result;
}

test "DC offset and subthreshold energy stay local; sensitivity is configurable" {
    const dc = repeated(&.{ 0xff, 0x7f }, 960);
    const quiet = repeated(&.{ 128, 0, 128, 255 }, 480); // +/-128, about -48 dBFS
    var normal = Gate.init(48_000, -42);
    var sensitive = Gate.init(48_000, -50);
    for (0..30) |_| {
        try std.testing.expectEqual(0, normal.push(&dc).len);
        try std.testing.expectEqual(0, normal.push(&quiet).len);
    }
    for (0..3) |_| _ = sensitive.push(&quiet);
    try std.testing.expect(sensitive.active);
}

test "short noises do not open; brief pauses do not close or duplicate audio" {
    const loud = comptime repeated(&.{ 0, 128, 255, 127 }, 80);
    const silence = comptime repeated(&.{0}, 320);
    var gate = Gate.init(8_000, -42);
    for (0..2) |_| try std.testing.expectEqual(0, gate.push(&loud).len);
    for (0..15) |_| try std.testing.expectEqual(0, gate.push(&silence).len);
    for (0..2) |_| try std.testing.expectEqual(0, gate.push(&loud).len);
    try std.testing.expectEqualSlices(u8, &(repeated(&silence, 10) ++ repeated(&loud, 3)), gate.push(&loud));
    for (0..29) |_| try std.testing.expectEqualSlices(u8, &silence, gate.push(&silence));
    try std.testing.expectEqualSlices(u8, &loud, gate.push(&loud));
    for (0..30) |_| try std.testing.expectEqualSlices(u8, &silence, gate.push(&silence));
    try std.testing.expect(!gate.active);
    try std.testing.expectEqual(0, gate.push(&silence).len);
    for (0..2) |_| _ = gate.push(&loud);
    try std.testing.expectEqualSlices(u8, &(silence ++ repeated(&loud, 3)), gate.push(&loud));
    try std.testing.expectEqualSlices(u8, loud[0..2], gate.push(loud[0..2]));
}
