stderr_buffer: []u8,
stderr_writer: std.Io.File.Writer,
stdout_writer: std.Io.File.Writer,
verbose: bool,

io: std.Io,

pub fn init(
    io: std.Io,
    p_stderr_buffer: []u8,
    p_stdout_buffer: []u8,
) Log {
    const stderr_writer = std.Io.File.stderr().writer(io, p_stderr_buffer);
    const stdout_writer = std.Io.File.stdout().writer(io, p_stdout_buffer);

    return .{
        .stderr_buffer = p_stderr_buffer,
        .stderr_writer = stderr_writer,
        .stdout_writer = stdout_writer,
        .verbose = false,
        .io = io,
    };
}

pub fn deinit(self: *Log) void {
    _ = &self;
}

pub fn stdout(self: *Log, comptime p_fmt: []const u8, p_args: anytype) void {
    const w = &self.stdout_writer.interface;
    defer w.flush() catch {};
    w.print(p_fmt, p_args) catch return;
}

pub fn err(
    self: *Log,
    p_src: std.lang.SourceLocation,
    comptime p_fmt: []const u8,
    p_args: anytype,
) void {
    self.writeLog(p_src, .red, "error", p_fmt, p_args);
}

pub fn warn(
    self: *Log,
    p_src: std.lang.SourceLocation,
    comptime p_fmt: []const u8,
    p_args: anytype,
) void {
    self.writeLog(p_src, .yellow, " warn", p_fmt, p_args);
}

pub fn debug(
    self: *Log,
    p_src: std.lang.SourceLocation,
    comptime p_fmt: []const u8,
    p_args: anytype,
) void {
    if (builtin.mode != .debug) {
        return;
    }
    self.writeLog(p_src, .magenta, "debug", p_fmt, p_args);
}

fn writeLog(
    self: *Log,
    p_src: std.lang.SourceLocation,
    p_color: std.Io.Terminal.Color,
    comptime p_header: []const u8,
    comptime p_fmt: []const u8,
    p_args: anytype,
) void {
    const locked = self.io.lockStderr(self.stderr_buffer, null) catch return;
    defer self.io.unlockStderr();

    const t = locked.terminal();
    const w = t.writer;

    t.setColor(p_color) catch return;
    t.setColor(.bold) catch return;
    w.writeAll(p_header ++ ":") catch return;
    t.setColor(.reset) catch return;

    w.print(" " ++ p_fmt ++ " ", p_args) catch return;

    t.setColor(.dim) catch return;
    w.print("({s}:{d})\n", .{ p_src.file, p_src.line }) catch return;
    t.setColor(.reset) catch return;

    w.flush() catch return;
}

const builtin = @import("builtin");
const Log = @This();
const std = @import("std");
