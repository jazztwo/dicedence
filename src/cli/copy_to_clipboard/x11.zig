const xclip_commands = [_][]const u8{
    "xclip",
    "-selection",
    "clipboard",
};

const xsel_commands = [_][]const u8{
    "xsel",
    "-b",
};

pub fn copyToClipboard(
    gpa: std.mem.Allocator,
    io: std.Io,
    p_environ_map: *const std.process.Environ.Map,
    p_str: []const u8,
) !void {
    _ = &gpa;

    if (pipeToClipboard(io, p_environ_map, p_str, &xclip_commands)) |_| {
        return;
    } else |_| {}

    try pipeToClipboard(io, p_environ_map, p_str, &xsel_commands);
}

fn pipeToClipboard(
    io: std.Io,
    p_environ_map: *const std.process.Environ.Map,
    p_str: []const u8,
    p_argv: []const []const u8,
) !void {
    var child_process = try std.process.spawn(io, .{
        .argv = p_argv,
        .cwd = .{ .path = "/" },
        .environ_map = p_environ_map,
        .stdin = .pipe,
        .stderr = .ignore,
        .stdout = .ignore,
    });
    defer child_process.kill(io);

    if (child_process.stdin) |stdin| {
        // Thanks a lot to:
        // https://zigtutorial.org/processes/#talking-to-a-child-through-pipes
        defer child_process.stdin = null;
        defer stdin.close(io);
        try stdin.writeStreamingAll(io, p_str);
    }

    _ = try child_process.wait(io);
}

const std = @import("std");
