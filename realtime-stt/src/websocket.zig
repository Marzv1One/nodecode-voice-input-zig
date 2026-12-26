const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_max_message_size: usize = 16 * 1024 * 1024;
const websocket_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,
};

pub const Message = struct {
    opcode: Opcode,
    data: []u8,
    allocator: Allocator,

    pub fn deinit(self: *Message) void {
        self.allocator.free(self.data);
        self.* = undefined;
    }
};

pub const PeerClose = struct {
    code: u16,
    reason: []const u8,
};

const Frame = struct {
    fin: bool,
    opcode: Opcode,
    data: []u8,
};

/// A WebSocket connection upgraded through std.http.Client.
///
/// The HTTP request is detached from the request object after a validated
/// 101 response. The caller must call deinit after all users of the connection
/// have stopped; deinit returns the connection to the HTTP client's pool as a
/// closing connection.
pub const Client = struct {
    allocator: Allocator,
    io: Io,
    http_client: *std.http.Client,
    connection: *std.http.Client.Connection,
    write_mutex: Io.Mutex = .init,
    close_sent: bool = false,
    max_message_size: usize = default_max_message_size,
    peer_close_code: ?u16 = null,
    peer_close_reason_buffer: [123]u8 = undefined,
    peer_close_reason_len: usize = 0,

    pub fn connect(
        allocator: Allocator,
        io: Io,
        http_client: *std.http.Client,
        endpoint: []const u8,
        api_key: []const u8,
    ) !Client {
        var uri = try std.Uri.parse(endpoint);
        if (std.ascii.eqlIgnoreCase(uri.scheme, "wss")) {
            uri.scheme = "https";
        } else if (std.ascii.eqlIgnoreCase(uri.scheme, "ws")) {
            uri.scheme = "http";
        } else {
            return error.UnsupportedWebSocketScheme;
        }
        if (uri.host == null or uri.user != null or uri.password != null or uri.fragment != null)
            return error.InvalidWebSocketEndpoint;
        if (uri.path.isEmpty()) uri.path = .{ .percent_encoded = "/" };

        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        var key_buffer: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buffer, &nonce);

        var accept_input: [60]u8 = undefined;
        @memcpy(accept_input[0..key.len], key);
        @memcpy(accept_input[key.len..], websocket_guid);
        var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        std.crypto.hash.Sha1.hash(&accept_input, &digest, .{});
        var expected_buffer: [28]u8 = undefined;
        const expected_accept = std.base64.standard.Encoder.encode(&expected_buffer, &digest);

        const authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
        defer allocator.free(authorization);
        const extra_headers = [_]std.http.Header{
            .{ .name = "upgrade", .value = "websocket" },
            .{ .name = "connection", .value = "Upgrade" },
            .{ .name = "sec-websocket-key", .value = key },
            .{ .name = "sec-websocket-version", .value = "13" },
            .{ .name = "authorization", .value = authorization },
        };

        var request = try http_client.request(.GET, uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{
                .authorization = .omit,
                .connection = .omit,
                .accept_encoding = .omit,
            },
            .extra_headers = &extra_headers,
        });
        errdefer {
            if (request.connection) |connection| connection.closing = true;
            request.deinit();
        }

        try request.sendBodiless();
        const response = try request.receiveHead(&.{});
        if (response.head.status != .switching_protocols) {
            std.debug.print("websocket: upgrade returned HTTP {d} {s}\n", .{
                @backingInt(response.head.status), response.head.reason,
            });
            return error.WebSocketUpgradeFailed;
        }

        var upgrade_ok = false;
        var connection_ok = false;
        var accept_ok = false;
        var headers = response.head.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "upgrade")) {
                upgrade_ok = std.ascii.eqlIgnoreCase(std.mem.trim(u8, header.value, " \t"), "websocket");
            } else if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
                connection_ok = hasToken(header.value, "upgrade");
            } else if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-accept")) {
                accept_ok = std.mem.eql(u8, std.mem.trim(u8, header.value, " \t"), expected_accept);
            }
        }
        if (!upgrade_ok or !connection_ok or !accept_ok) return error.InvalidWebSocketHandshake;

        const connection = request.connection orelse return error.WebSocketConnectionMissing;
        request.connection = null;
        connection.closing = false;
        request.deinit();

        return .{
            .allocator = allocator,
            .io = io,
            .http_client = http_client,
            .connection = connection,
        };
    }

    pub fn deinit(self: *Client) void {
        self.connection.closing = true;
        self.http_client.connection_pool.release(self.connection, self.io);
        self.* = undefined;
    }

    /// Wake a blocked reader after a fatal sender error. The connection is
    /// still released exactly once by deinit.
    pub fn abort(self: *Client) void {
        self.connection.closing = true;
        self.connection.stream_reader.stream.shutdown(self.io, .both) catch {};
    }

    pub fn sendText(self: *Client, payload: []const u8) !void {
        return self.sendFrame(.text, payload);
    }

    pub fn sendBinary(self: *Client, payload: []const u8) !void {
        return self.sendFrame(.binary, payload);
    }

    pub fn sendClose(self: *Client, payload: []const u8) !void {
        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.close_sent) return;
        try self.sendFrameLocked(.close, payload);
        self.close_sent = true;
    }

    fn sendFrame(self: *Client, opcode: Opcode, payload: []const u8) !void {
        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);
        try self.sendFrameLocked(opcode, payload);
    }

    fn sendFrameLocked(self: *Client, opcode: Opcode, payload: []const u8) !void {
        var header: [14]u8 = undefined;
        header[0] = 0x80 | @as(u8, @backingInt(opcode));
        var header_len: usize = 2;
        if (payload.len <= 125) {
            header[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= std.math.maxInt(u16)) {
            header[1] = 0x80 | 126;
            std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header[1] = 0x80 | 127;
            std.mem.writeInt(u64, header[2..10], @intCast(payload.len), .big);
            header_len = 10;
        }

        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        @memcpy(header[header_len..][0..4], &mask);
        header_len += 4;

        const writer = self.connection.writer();
        try writer.writeAll(header[0..header_len]);
        if (payload.len != 0) {
            const masked = try self.allocator.alloc(u8, payload.len);
            defer self.allocator.free(masked);
            for (payload, 0..) |byte, index| masked[index] = byte ^ mask[index % 4];
            try writer.writeAll(masked);
        }
        try self.connection.flush();
    }

    /// The latest peer close frame, if one has been received. Code 1005 means
    /// the peer closed without a status code, as designated by RFC 6455.
    pub fn peerClose(self: *const Client) ?PeerClose {
        const code = self.peer_close_code orelse return null;
        return .{
            .code = code,
            .reason = self.peer_close_reason_buffer[0..self.peer_close_reason_len],
        };
    }

    /// Read one complete data message, answering control frames along the way.
    /// A null result means the peer sent a close frame or cleanly ended the
    /// stream; peerClose distinguishes those cases. The returned message owns
    /// its data.
    pub fn readMessage(self: *Client, allocator: Allocator) !?Message {
        var fragmented_opcode: ?Opcode = null;
        var fragments: std.ArrayList(u8) = .empty;
        defer fragments.deinit(allocator);

        while (true) {
            const frame = self.readFrame(allocator) catch |err| switch (err) {
                error.EndOfStream => return null,
                else => |e| return e,
            };
            var frame_owned = true;
            defer if (frame_owned) allocator.free(frame.data);

            switch (frame.opcode) {
                .ping => {
                    try self.sendFrame(.pong, frame.data);
                    allocator.free(frame.data);
                    frame_owned = false;
                    continue;
                },
                .pong => {
                    allocator.free(frame.data);
                    frame_owned = false;
                    continue;
                },
                .close => {
                    if (frame.data.len == 1) return error.InvalidCloseFrame;
                    if (frame.data.len >= 2) {
                        self.peer_close_code = std.mem.readInt(u16, frame.data[0..2], .big);
                        const reason = frame.data[2..];
                        if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidCloseFrame;
                        @memcpy(self.peer_close_reason_buffer[0..reason.len], reason);
                        self.peer_close_reason_len = reason.len;
                    } else {
                        self.peer_close_code = 1005;
                        self.peer_close_reason_len = 0;
                    }
                    try self.sendClose(frame.data);
                    allocator.free(frame.data);
                    frame_owned = false;
                    return null;
                },
                .text, .binary => {
                    if (fragmented_opcode != null) return error.UnexpectedDataFrame;
                    if (frame.fin) {
                        const message = Message{
                            .opcode = frame.opcode,
                            .data = frame.data,
                            .allocator = allocator,
                        };
                        frame_owned = false;
                        return message;
                    }
                    fragmented_opcode = frame.opcode;
                },
                .continuation => {
                    if (fragmented_opcode == null) return error.UnexpectedContinuationFrame;
                },
                else => return error.UnsupportedOpcode,
            }

            if (frame.data.len > self.max_message_size - fragments.items.len)
                return error.WebSocketMessageTooBig;
            try fragments.appendSlice(allocator, frame.data);
            allocator.free(frame.data);
            frame_owned = false;

            if (frame.fin) {
                const data = try fragments.toOwnedSlice(allocator);
                return Message{
                    .opcode = fragmented_opcode.?,
                    .data = data,
                    .allocator = allocator,
                };
            }
        }
    }

    fn readFrame(self: *Client, allocator: Allocator) !Frame {
        const reader = self.connection.reader();
        const first = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => |e| return e,
        };
        const second = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedFrame,
            else => |e| return e,
        };
        const head = [2]u8{ first, second };
        if (head[0] & 0x70 != 0) return error.UnsupportedWebSocketExtension;
        const fin = head[0] & 0x80 != 0;
        const opcode: Opcode = @fromBackingInt(@intCast(head[0] & 0x0f));
        if (head[1] & 0x80 != 0) return error.MaskedServerFrame;

        var payload_len: u64 = head[1] & 0x7f;
        if (payload_len == 126) {
            const extended = reader.takeArray(2) catch |err| switch (err) {
                error.EndOfStream => return error.TruncatedFrame,
                else => |e| return e,
            };
            payload_len = std.mem.readInt(u16, extended, .big);
        } else if (payload_len == 127) {
            const extended = reader.takeArray(8) catch |err| switch (err) {
                error.EndOfStream => return error.TruncatedFrame,
                else => |e| return e,
            };
            payload_len = std.mem.readInt(u64, extended, .big);
            if (payload_len & (@as(u64, 1) << 63) != 0) return error.InvalidFrameLength;
        }

        const is_control = switch (opcode) {
            .close, .ping, .pong => true,
            else => false,
        };
        if (is_control and (!fin or payload_len > 125)) return error.InvalidControlFrame;
        if (payload_len > self.max_message_size or payload_len > std.math.maxInt(usize))
            return error.WebSocketMessageTooBig;

        const data = reader.readAllocAll(allocator, @intCast(payload_len)) catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedFrame,
            else => |e| return e,
        };
        return .{ .fin = fin, .opcode = opcode, .data = data };
    }
};

fn hasToken(value: []const u8, token: []const u8) bool {
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), token)) return true;
    }
    return false;
}

test "WebSocket accept is RFC 6455 example" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    var input: [60]u8 = undefined;
    @memcpy(input[0..key.len], key);
    @memcpy(input[key.len..], websocket_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    std.crypto.hash.Sha1.hash(&input, &digest, .{});
    var output: [28]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&output, &digest);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", encoded);
}

test "connection header tokens are case insensitive" {
    try std.testing.expect(hasToken("keep-alive, Upgrade", "upgrade"));
    try std.testing.expect(!hasToken("keep-alive", "upgrade"));
}
