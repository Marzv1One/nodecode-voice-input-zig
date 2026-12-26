//! Test root: importing each module includes its unit tests.

test {
    _ = @import("main.zig");
    _ = @import("vad.zig");
    _ = @import("websocket.zig");
    _ = @import("protocol.zig");
    _ = @import("capture.zig");
}
