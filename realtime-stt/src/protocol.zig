const std = @import("std");

const Allocator = std.mem.Allocator;

pub const input_audio_end = "{\"type\":\"input_audio.end\"}";
pub const input_audio_flush = "{\"type\":\"input_audio.flush\"}";

pub const SessionOptions = struct {
    sample_rate: u32 = 16_000,
    language: ?[]const u8 = null,
    context_bias: []const []const u8 = &.{},
    target_streaming_delay_ms: ?u32 = null,

    pub fn validate(self: SessionOptions) !void {
        if (self.sample_rate < 8_000 or self.sample_rate > 48_000)
            return error.InvalidSampleRate;
        if (self.context_bias.len > 100) return error.TooManyContextBiasTerms;
        for (self.context_bias) |term| {
            const count = std.unicode.utf8CountCodepoints(term) catch return error.InvalidContextBias;
            if (count > 200) return error.ContextBiasTermTooLong;
        }
        if (self.target_streaming_delay_ms) |delay| {
            if (delay != 2_400 and
                (delay < 80 or delay > 1_200 or delay % 80 != 0))
                return error.InvalidStreamingDelay;
        }
    }
};

pub fn sessionUpdate(allocator: Allocator, options: SessionOptions) ![]u8 {
    try options.validate();
    const AudioFormat = struct {
        encoding: []const u8 = "pcm_s16le",
        sample_rate: u32,
    };
    const Session = struct {
        audio_format: AudioFormat,
        language: ?[]const u8,
        context_bias: ?[]const []const u8,
        target_streaming_delay_ms: ?u32,
    };
    const Update = struct {
        type: []const u8 = "session.update",
        session: Session,
    };
    const update = Update{
        .session = .{
            .audio_format = .{ .sample_rate = options.sample_rate },
            .language = options.language,
            .context_bias = if (options.context_bias.len == 0) null else options.context_bias,
            .target_streaming_delay_ms = options.target_streaming_delay_ms,
        },
    };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.json.Stringify.value(update, .{ .emit_null_optional_fields = false }, &output.writer);
    return output.toOwnedSlice();
}

pub fn audioAppend(allocator: Allocator, pcm: []const u8) ![]u8 {
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(pcm.len));
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, pcm);
    const Event = struct {
        type: []const u8 = "input_audio.append",
        audio: []const u8,
    };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.json.Stringify.value(Event{ .audio = encoded }, .{}, &output.writer);
    return output.toOwnedSlice();
}

pub fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const field = objectField(value, name) orelse return null;
    return switch (field) {
        .string => |string| string,
        else => null,
    };
}

pub fn objectField(value: std.json.Value, name: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |object| object.get(name),
        else => null,
    };
}

pub fn eventType(value: std.json.Value) ![]const u8 {
    return stringField(value, "type") orelse error.MissingEventType;
}

pub fn writeJson(allocator: Allocator, value: std.json.Value) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.json.Stringify.value(value, .{}, &output.writer);
    return output.toOwnedSlice();
}

test "session update declares PCM before audio and omits unset options" {
    const allocator = std.testing.allocator;
    const encoded = try sessionUpdate(allocator, .{ .sample_rate = 16_000 });
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"type\":\"session.update\",\"session\":{\"audio_format\":{\"encoding\":\"pcm_s16le\",\"sample_rate\":16000}}}",
        encoded,
    );
}

test "session update includes language bias and delay" {
    const allocator = std.testing.allocator;
    const terms = [_][]const u8{ "Zig", "OpenRouter" };
    const encoded = try sessionUpdate(allocator, .{
        .sample_rate = 24_000,
        .language = "en",
        .context_bias = &terms,
        .target_streaming_delay_ms = 240,
    });
    defer allocator.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("session.update", try eventType(parsed.value));
    const session = objectField(parsed.value, "session").?;
    try std.testing.expectEqualStrings("en", stringField(session, "language").?);
    try std.testing.expectEqual(@as(i64, 240), objectField(session, "target_streaming_delay_ms").?.integer);
}

test "audio append is base64 JSON" {
    const allocator = std.testing.allocator;
    const encoded = try audioAppend(allocator, "abc");
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("{\"type\":\"input_audio.append\",\"audio\":\"YWJj\"}", encoded);
}

test "session option validation" {
    try std.testing.expectError(error.InvalidSampleRate, (SessionOptions{ .sample_rate = 4_000 }).validate());
    try std.testing.expectError(error.InvalidStreamingDelay, (SessionOptions{ .target_streaming_delay_ms = 100 }).validate());
    try std.testing.expectError(error.InvalidStreamingDelay, (SessionOptions{ .target_streaming_delay_ms = 1_280 }).validate());
    try (SessionOptions{ .target_streaming_delay_ms = 2_400 }).validate();
}
