pub fn main(p_init: std.process.Init) !void {
    const io = p_init.io;
    const arena = p_init.arena.allocator();
    const args = try p_init.minimal.args.toSlice(arena);

    if (args.len <= 1) {
        return error.InsufficientArgs;
    }

    const cli_output_path = args[1];

    const cli_output_file = try std.Io.Dir.cwd().createFile(io, cli_output_path, .{});
    defer cli_output_file.close(io);

    var file_writer_buffer: [256]u8 = undefined;
    var file_writer = cli_output_file.writer(io, &file_writer_buffer);

    try createCliParams(arena, &file_writer.interface);
}

fn createCliParams(arena: std.mem.Allocator, w: *std.Io.Writer) !void {
    defer w.flush() catch {};
    try w.writeAll("const ParamEnum = enum {\n");
    var underscore_list: std.ArrayList([]const u8) = .empty;

    for (cli_params.flags) |param| {
        const underscore = try std.mem.replaceOwned(u8, arena, param.long, "-", "_");
        try underscore_list.append(arena, underscore);

        try w.print(
            \\    {s},
            \\
        , .{underscore});
    }

    try w.writeAll(
        \\    positionals,
        \\};
        \\
    );

    try w.writeAll(
        \\
        \\const params = [_]clap.Param(ParamEnum){
        \\
    );

    for (0..cli_params.flags.len) |i| {
        try w.print(
            \\    .{{
            \\        .id = .{s},
            \\        .names = .{{ .short = {s}, .long = "{s}" }},
            \\        .takes_value = .{s},
            \\    }},
            \\
        , .{
            underscore_list.items[i],
            if (cli_params.flags[i].short) |short| try arena.print("'{c}'", .{short}) else "null",
            cli_params.flags[i].long,
            if (cli_params.flags[i].takes_value) "one" else "none",
        });
    }

    try w.writeAll(
        \\    .{ .id = .positionals, .takes_value = .one },
        \\};
        \\
    );

    try w.writeAll(
        \\
        \\pub fn parser(comptime IterType: type, p_iter: *IterType) clap.streaming.Clap(ParamEnum, IterType) {
        \\    return .{
        \\        .params = &params,
        \\        .iter = p_iter,
        \\    };
        \\}
        \\
    );

    try writeHelpUsage(arena, w);

    try w.writeAll(
        \\
        \\const clap = @import("clap");
        \\const std = @import("std");
        \\
    );
}

fn writeHelpUsage(arena: std.mem.Allocator, w: *std.Io.Writer) !void {
    const terminal_length: usize = 80;

    try w.writeAll(
        \\
        \\const help_usage_string =
        \\
    );

    try w.writeAll(
        \\    \\Usage: {s} [options] 
    );

    {
        var allocating: std.Io.Writer.Allocating = .init(arena);
        const aw = &allocating.writer;

        for (cli_params.arguments) |arg| {
            try aw.print("<{s}> ", .{arg.name});
        }

        aw.undo(1);
        try w.writeAll(aw.buffered());
    }

    try w.writeAll(
        \\
        \\    \\
        \\    \\
    );

    {
        var remaining_length = terminal_length;
        var allocating: std.Io.Writer.Allocating = .init(arena);
        const aw = &allocating.writer;
        var token_iter = std.mem.tokenizeScalar(
            u8,
            cli_params.summary ++ ". " ++ cli_params.cli_description,
            ' ',
        );

        while (true) {
            const peek = token_iter.peek() orelse break;

            if (remaining_length >= peek.len) {
                try aw.writeAll(peek);
                remaining_length -= peek.len;
                _ = token_iter.next().?;

                if (token_iter.peek()) |_| {
                    try aw.writeByte(' ');
                    remaining_length = std.math.sub(usize, remaining_length, 1) catch 0;
                }
            } else {
                aw.undo(1);
                try aw.writeAll("\n    \\\\");
                remaining_length = terminal_length;
            }
        }

        try w.writeAll(aw.buffered());
        try w.writeAll("\n    \\\\\n");
    }

    const max_length = block: {
        var max_length: usize = 0;
        for (cli_params.arguments) |arg| {
            max_length = @max(max_length, "<>".len + arg.name.len);
        }
        for (cli_params.flags) |param| {
            max_length = @max(max_length, "-c, --".len + param.long.len);
        }
        break :block max_length;
    };

    const left_length = 6 + max_length;
    const right_length = terminal_length - left_length;

    try w.writeAll("    \\\\Arguments:\n");

    {
        var allocating: std.Io.Writer.Allocating = .init(arena);
        const aw = &allocating.writer;

        for (cli_params.arguments) |arg| {
            try aw.writeAll("    \\\\  ");

            try aw.print("<{s}>", .{arg.name});

            const remaining = left_length - (arg.name.len + 2 + 2);
            for (0..remaining) |_| {
                try aw.writeByte(' ');
            }

            try writeDescription(
                arg.description,
                left_length,
                right_length,
                aw,
            );
        }
        try w.writeAll(aw.buffered());
    }

    try w.writeAll("    \\\\\n    \\\\Options:\n");

    {
        var allocating: std.Io.Writer.Allocating = .init(arena);
        const aw = &allocating.writer;

        for (cli_params.flags) |param| {
            try aw.writeAll("    \\\\  ");

            if (param.short) |short| {
                try aw.print("-{c}, ", .{short});
            } else {
                try aw.writeAll("    ");
            }

            try aw.print("--{s}", .{param.long});

            // `2` -> the length of the long flag (including the "--")
            // `4` -> the length of the short flag (e.g. "-c, ") (including the
            //        comma and the space)
            // `2` -> the width of the left margin
            const remaining = left_length - (param.long.len + 2 + 4 + 2);

            for (0..remaining) |_| {
                try aw.writeByte(' ');
            }

            try writeDescription(
                param.cli_description,
                left_length,
                right_length,
                aw,
            );
        }

        try w.writeAll(aw.buffered());
    }

    try w.writeAll("    \\\\\n;\n");

    try w.writeAll(
        \\
        \\pub fn printUsage(p_argv0: ?[:0]const u8, p_default_argv: []const u8, p_writer: *std.Io.Writer) void {
        \\    const argv = if (p_argv0) |argv0| b: {
        \\        @branchHint(.likely);
        \\        break :b argv0[0..];
        \\    } else p_default_argv;
        \\
        \\    defer p_writer.flush() catch {};
        \\
        \\    p_writer.print(help_usage_string, .{argv}) catch return;
        \\}
        \\
    );
}

fn writeDescription(
    p_description: []const u8,
    p_left_length: usize,
    p_right_length: usize,
    w: *std.Io.Writer,
) !void {
    var token_iter = std.mem.tokenizeScalar(u8, p_description, ' ');
    var remaining_length = p_right_length;

    while (token_iter.peek()) |peek| {
        const is_newline = std.mem.endsWith(u8, peek, "\n");
        const word = if (is_newline) peek[0 .. peek.len - 1] else peek;

        if (remaining_length >= word.len) {
            try w.writeAll(word);
            remaining_length -= word.len;
            _ = token_iter.next().?;

            if (token_iter.peek()) |_| {
                try w.writeByte(' ');

                remaining_length = std.math.sub(usize, remaining_length, 1) catch 0;
            }
        } else {
            try newline(w, p_left_length);
            remaining_length = p_right_length;
        }

        if (is_newline) {
            try newline(w, p_left_length);
            remaining_length = p_right_length;
        }
    }

    try w.writeByte('\n');
}

fn newline(w: *std.Io.Writer, p_length: usize) !void {
    w.undo(1);
    try w.writeAll("\n    \\\\");

    for (0..p_length) |_| {
        try w.writeByte(' ');
    }
}

const cli_params = @import("cli_params.zig");
const std = @import("std");
