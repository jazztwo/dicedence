pub fn main(init: std.process.Init.Minimal) u8 {
    var ret: u8 = 0;
    var sigint_called = false;

    // Ignore SIGPIPE
    switch (builtin.os.tag) {
        .linux => {
            const sigpipe_act: std.posix.Sigaction = .{
                .flags = 0,
                .handler = .{ .handler = std.os.linux.SIG.IGN },
                .mask = std.os.linux.sigemptyset(),
            };

            std.posix.sigaction(.PIPE, &sigpipe_act, null);
        },
        else => {},
    }

    {
        var safe_allocator = switch (builtin.mode) {
            .fast => {},
            else => std.heap.SafeAllocator.init(std.heap.page_allocator, .{}),
        };
        defer switch (builtin.mode) {
            .fast => {},
            else => _ = safe_allocator.deinit(),
        };

        const gpa2 = switch (builtin.mode) {
            .fast => std.heap.smp_allocator,
            else => safe_allocator.allocator(),
        };

        var count_allocator = switch (builtin.mode) {
            .debug => CountAllocator.init(gpa2),
            else => {},
        };
        const gpa = switch (builtin.mode) {
            .debug => count_allocator.allocator(),
            else => gpa2,
        };

        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();

        const io = threaded.io();

        var stderr_buffer: [256]u8 = undefined;
        var stdout_buffer: [256]u8 = undefined;

        var log: Log = .init(io, &stderr_buffer, &stdout_buffer);
        defer log.deinit();

        cli(.{
            .minimal = init,
            .arena = undefined,
            .gpa = gpa,
            .io = io,
            .environ_map = undefined,
            .preopens = undefined,
        }, &log) catch |err| {
            switch (err) {
                error.Sigint => sigint_called = true,
                else => {
                    if (ret == 0) {
                        ret = 1;
                    }

                    log.err(@src(), "{s} (ret: {d})", .{ @errorName(err), ret });
                },
            }
        };

        log.debug(@src(), "{f}", .{count_allocator});
    }

    if (sigint_called) {
        switch (builtin.os.tag) {
            .linux => {
                std.posix.raise(.INT) catch {};
            },
            else => {},
        }
    }

    return ret;
}

fn cli(p_init: std.process.Init, p_log: *Log) !void {
    const io = p_init.io;
    const gpa = p_init.gpa;

    var environ_map = try std.process.Environ.createMap(.{ .block = p_init.minimal.environ.block }, gpa);
    defer environ_map.deinit();

    var options: Options = .empty;
    defer options.deinit(gpa);

    if (environ_map.get("DICEDENCE_WORD_COUNT")) |value| {
        options.global_word_count = parseWordCount(value) catch blk: {
            p_log.warn(@src(), "Env var `DICEDCENCE_WORD_COUNT` contains an invalid value; reverting to default value", .{});
            break :blk 8;
        };
    }

    {
        var iter = try p_init.minimal.args.iterateAllocator(gpa);
        defer iter.deinit();

        const argv0 = iter.next();

        parseArgs(
            @TypeOf(iter),
            gpa,
            &iter,
            argv0,
            &options,
            p_log,
        ) catch |err| switch (err) {
            error.ExitEarly => return,
            else => |err2| return err2,
        };
    }

    const password = try getPassword(gpa, io, p_log);
    defer {
        std.crypto.secureZero(u8, password);
        gpa.free(password);
    }

    var key = try dicedence.generateKey(gpa, io, options.username, password);
    defer std.crypto.secureZero(u8, &key);

    var passphrases_list: std.ArrayList(struct {
        sitename: []const u8,
        passphrases: []u8,
    }) = .empty;

    defer {
        for (passphrases_list.items) |item| {
            std.crypto.secureZero(u8, item.passphrases);
            gpa.free(item.passphrases);
        }
        passphrases_list.deinit(gpa);
    }

    for (options.sitenames.items) |sitename| {
        const passphrases = try dicedence.generatePassphrases(
            gpa,
            sitename.name,
            sitename.counter.?,
            sitename.word_count.?,
            key,
        );
        errdefer {
            std.crypto.secureZero(u8, passphrases);
            gpa.free(passphrases);
        }

        try passphrases_list.append(gpa, .{
            .sitename = sitename.name,
            .passphrases = passphrases,
        });
    }

    output_block: {
        clipboard_block: {
            if (options.copy_to_clipboard) {
                var output: []u8 = &.{};

                var joined: std.Io.Writer.Allocating = .init(gpa);
                defer {
                    std.crypto.secureZero(u8, joined.written());
                    joined.deinit();
                }

                switch (passphrases_list.items.len) {
                    0 => unreachable,
                    1 => output = passphrases_list.items[0].passphrases,
                    else => {
                        for (passphrases_list.items) |item| {
                            joined.writer.writeAll(item.passphrases) catch {
                                break :clipboard_block;
                            };

                            joined.writer.writeByte('\n') catch {
                                break :clipboard_block;
                            };
                        }

                        output = joined.written();
                    },
                }

                if (copyToClipboard(
                    gpa,
                    io,
                    &environ_map,
                    output,
                )) |_| {
                    break :output_block;
                } else |err| {
                    p_log.err(@src(), "{s}", .{@errorName(err)});
                }
            }
        }

        for (passphrases_list.items) |item| {
            p_log.stdout("{s}: {s}\n", .{ item.sitename, item.passphrases });
        }
    }
}

fn getPassword(
    gpa: std.mem.Allocator,
    io: std.Io,
    p_log: *Log,
) ![]u8 {
    var stdin_buffer: [128]u8 = undefined;
    const stdin = std.Io.File.stdin();
    var stdin_reader = stdin.reader(io, &stdin_buffer);
    const r = &stdin_reader.interface;

    var old_termios: std.os.linux.termios = undefined;
    if (0 != std.os.linux.tcgetattr(stdin.handle, &old_termios)) {
        return error.Termios;
    }
    var new_termios = old_termios;
    new_termios.lflag.ECHO = false;

    // Disable sending INTR signal.
    new_termios.lflag.ISIG = false;

    new_termios.lflag.ICANON = false;

    if (0 != std.os.linux.tcsetattr(stdin.handle, .NOW, &new_termios)) {
        return error.Termios;
    }
    defer _ = std.os.linux.tcsetattr(stdin.handle, .NOW, &old_termios);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const w = &p_log.stderr_writer.interface;
    var string: []u8 = undefined;

    while (true) {
        try w.writeAll("Password (min 6 letters): ");
        try w.flush();

        string = try readUntilNewline(arena.allocator(), r);

        try w.writeByte('\n');
        try w.flush();

        dicedence.validatePassword(string) catch |err| switch (err) {
            error.PasswordTooShort => {
                try w.writeAll("Password is too short!\n");
                try w.flush();
                _ = arena.reset(.retain_capacity);
                continue;
            },
            else => return err,
        };
        break;
    }
    return gpa.dupe(u8, string);
}

const Options = struct {
    username: []u8,
    sitenames: std.ArrayList(Site),
    global_counter: u32,
    global_word_count: u8,
    copy_to_clipboard: bool,

    const Site = struct {
        counter: ?u32,
        word_count: ?u8,
        name: []u8,
    };

    const empty = Options{
        .username = &.{},
        .sitenames = .empty,
        .global_counter = 0,
        .global_word_count = 8,
        .copy_to_clipboard = false,
    };

    fn deinit(self: *Options, gpa: std.mem.Allocator) void {
        gpa.free(self.username);

        for (self.sitenames.items) |sitename| {
            gpa.free(sitename.name);
        }
        self.sitenames.deinit(gpa);
    }
};

fn parseArgs(
    comptime IterType: type,
    gpa: std.mem.Allocator,
    p_iter: *IterType,
    p_argv0: ?[:0]const u8,
    p_options: *Options,
    p_log: *Log,
) !void {
    const ParamEnum = enum {
        counter,
        word_count,
        copy_to_clipboard,
        help,
        version,
        positionals,
    };

    const params = [_]clap.Param(ParamEnum){
        .{
            .id = .counter,
            .names = .{ .short = 'c', .long = "counter" },
            .takes_value = .one,
        },
        .{
            .id = .word_count,
            .names = .{ .short = 'w', .long = "word-count" },
            .takes_value = .one,
        },
        .{ .id = .copy_to_clipboard, .names = .{ .short = 'C', .long = "copy-to-clipboard" } },
        .{ .id = .help, .names = .{ .short = 'h', .long = "help" } },
        .{ .id = .version, .names = .{ .long = "version" } },
        .{ .id = .positionals, .takes_value = .one },
    };

    var parser = clap.streaming.Clap(ParamEnum, IterType){
        .params = &params,
        .iter = p_iter,
    };

    var username: ?[]u8 = null;
    errdefer if (username != null) {
        gpa.free(username.?);
    };
    var counter: ?u32 = null;
    var word_count: ?u8 = null;

    while (try parser.next()) |arg| {
        switch (arg.param.id) {
            .counter => counter = try parseCounter(arg.value.?),
            .word_count => word_count = try parseWordCount(arg.value.?),
            .copy_to_clipboard => p_options.copy_to_clipboard = true,
            .help => {
                try printUsage(p_argv0, &p_log.stdout_writer.interface);
                return error.ExitEarly;
            },
            .version => {
                p_log.stdout("{s} version {f}\n", .{ app.name, app.version });
                return error.ExitEarly;
            },
            .positionals => {
                defer counter = null;
                defer word_count = null;

                const trimmed_len = std.mem.trim(u8, arg.value.?, " ").len;

                if (username) |_| {
                    if (trimmed_len > 0) {
                        const dupe = try gpa.dupe(u8, arg.value.?);
                        errdefer gpa.free(dupe);

                        try p_options.sitenames.append(gpa, .{
                            .counter = counter,
                            .word_count = word_count,
                            .name = dupe,
                        });
                    }
                } else {
                    if (trimmed_len == 0) return error.EmptyUsername;

                    username = try gpa.dupe(u8, arg.value.?);

                    if (counter) |_counter| {
                        p_options.global_counter = _counter;
                    }
                    if (word_count) |_word_count| {
                        p_options.global_word_count = _word_count;
                    }
                }
            },
        }
    }

    if (username == null) return error.EmptyUsername;
    if (p_options.sitenames.items.len == 0) return error.EmptySitenames;

    for (p_options.sitenames.items) |*item| {
        if (item.counter == null) {
            item.counter = p_options.global_counter;
        }
        if (item.word_count == null) {
            item.word_count = p_options.global_word_count;
        }
    }
    p_options.username = username.?;
}

fn printUsage(p_argv0: ?[:0]const u8, p_writer: *std.Io.Writer) !void {
    const argv = if (p_argv0) |argv0| b: {
        @branchHint(.likely);
        break :b argv0[0..];
    } else app.cli_name;

    defer p_writer.flush() catch {};

    try p_writer.print(
        \\Usage: {s} [options] <name> <sitenames...>
        \\
        \\Deterministic password generator. The same name, master password and site name
        \\always produce the same password, so there is nothing to store or sync.
        \\You will be prompted for the master password.
        \\
        \\Arguments:
        \\  <name>                     Your name, used to derive the passwords
        \\  <sitenames...>             One or more sites to generate passwords for
        \\
        \\Options:
        \\  -c, --counter <n>          Counter used to derive a different password for
        \\                             the same site, e.g. after a reset or breach
        \\                             (0-4294967295, default: 0)
        \\  -w, --word-count <n>       Number of words in the generated password
        \\                             (6-12, default: $DICEDENCE_WORD_COUNT or 8)
        \\  -C, --copy-to-clipboard    Copy passwords to the clipboard instead of
        \\                             printing them, one per line
        \\  -h, --help                 Show this help and exit
        \\      --version              Show version information and exit
        \\
    , .{argv});
}

fn parseCounter(p_str: []const u8) !u32 {
    const as_int = try std.fmt.parseInt(u32, p_str, 0);
    return as_int;
}

fn parseWordCount(p_str: []const u8) !u8 {
    const as_int = try std.fmt.parseInt(u8, p_str, 0);
    if (as_int < 6) return error.TooSmall;
    if (as_int > 12) return error.TooBig;
    return as_int;
}

fn readUntilNewline(gpa: std.mem.Allocator, r: *std.Io.Reader) ![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(gpa);
    defer allocating.deinit();

    var seqs: std.ArrayList(u8) = .empty;
    defer seqs.deinit(gpa);

    while (true) {
        const b = try r.takeByte();
        const seq_length = try std.unicode.utf8ByteSequenceLength(b);

        switch (seq_length) {
            0 => unreachable,
            1 => {},
            else => {
                try allocating.writer.writeByte(b);
                try r.streamExact(&allocating.writer, seq_length - 1);
                try seqs.append(gpa, seq_length);
                continue;
            },
        }

        switch (b) {
            '\n', '\r' => break,
            0x7f => {
                if (seqs.pop()) |pop| {
                    allocating.writer.undo(pop);
                }
            },
            0x03 => {
                return error.Sigint;
            },
            else => {
                if (std.ascii.isPrint(b)) {
                    try allocating.writer.writeByte(b);
                    try seqs.append(gpa, 1);
                }
            },
        }
    }
    return allocating.toOwnedSlice();
}

test "read until newline" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var command: []const u8 = "foo\x7fbar\n";
    var fixed_reader: std.Io.Reader = .fixed(command);
    var message = try readUntilNewline(gpa, &fixed_reader);

    try testing.expectEqualStrings("fobar", message);

    command = "東方\x7f\x7f\x7f\x7f東方\x7fhou\n";
    fixed_reader = .fixed(command);
    message = try readUntilNewline(gpa, &fixed_reader);

    try testing.expectEqualStrings("東hou", message);
}

test "parseArgs" {
    const gpa = testing.allocator;

    var opts: Options = .empty;
    defer opts.deinit(gpa);

    var iter: clap.args.SliceIterator = .{
        .args = &.{"--not-exist"},
    };

    try testing.expectError(
        error.InvalidArgument,
        parseArgs(
            @TypeOf(iter),
            gpa,
            &iter,
            undefined,
            undefined,
            undefined,
        ),
    );

    iter.index = 0;
    iter.args = &.{"--copy-to-clipboard=foobar"};

    try testing.expectError(
        error.DoesntTakeValue,
        parseArgs(
            @TypeOf(iter),
            gpa,
            &iter,
            undefined,
            undefined,
            undefined,
        ),
    );

    iter.index = 0;
    iter.args = &.{
        "--counter", "1234", "-w12", "Alice", "examplar.com", "-c", "321", "examblob.com", "doesnot.gov",
    };

    try parseArgs(
        @TypeOf(iter),
        gpa,
        &iter,
        null,
        &opts,
        undefined,
    );

    try testing.expectEqual(1234, opts.global_counter);
    try testing.expectEqual(12, opts.global_word_count);
    try testing.expectEqualStrings("Alice", opts.username);
    try testing.expectEqual(3, opts.sitenames.items.len);

    try testing.expectEqual(321, opts.sitenames.items[1].counter);
    try testing.expectEqual(1234, opts.sitenames.items[2].counter);
}

const app = @import("app");
const builtin = @import("builtin");
const clap = @import("clap");
const CountAllocator = @import("CountAllocator.zig");
const dicedence = @import("dicedence");
const Log = @import("Log.zig");
const std = @import("std");
const testing = std.testing;

const copyToClipboard = @import("copy_to_clipboard.zig").copyToClipboard;
