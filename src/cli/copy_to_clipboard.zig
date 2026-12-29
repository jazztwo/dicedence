pub fn copyToClipboard(
    gpa: std.mem.Allocator,
    io: std.Io,
    p_environ_map: *const std.process.Environ.Map,
    p_str: []const u8,
) !void {
    switch (builtin.os.tag) {
        .linux => {
            if (wayland(gpa, io, p_environ_map, p_str)) |_| {
                return;
            } else |_| {}

            if (x11(gpa, io, p_environ_map, p_str)) |_| {
                return;
            } else |_| {}
        },
        else => {},
    }

    return error.CantCopyToClipboard;
}

const builtin = @import("builtin");
const std = @import("std");
const wayland = @import("copy_to_clipboard/wayland.zig").copyToClipboard;
const x11 = @import("copy_to_clipboard/x11.zig").copyToClipboard;
