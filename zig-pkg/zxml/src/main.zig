// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
//
// SPDX-License-Identifier: MIT

//! An event-stream dumper: prints what the parser sees, one event per line,
//! indented by nesting depth. It exists because the usual question about a
//! misbehaving document is not "what does the tree look like" but "where did
//! the parser stop agreeing with me", and a flat event stream answers that
//! directly. On a malformed document it reports the line and column.
//!
//! It doubles as a worked example of the library's API.

const std = @import("std");
const Io = std.Io;

const xml = @import("zxml");
const check = @import("check.zig");
const feeds = @import("feeds.zig");

const usage =
    \\usage: zxml [options] <file>...
    \\
    \\Dumps the event stream of an XML document, one event per line, indented
    \\by nesting depth. A file of `-` reads standard input.
    \\
    \\By default it dumps the event stream. With --check it reports on the
    \\document instead: whether it is well-formed, what encoding it is in and
    \\whether it really is, whether every text node and attribute decodes to
    \\valid UTF-8, and how much headroom it leaves against the parser's limits.
    \\Adding --feed also checks RSS, Atom, and OPML against the elements their
    \\specifications require.
    \\
    \\options:
    \\      --check        report on the document instead of dumping it
    \\      --feed         with --check, also apply the feed profile
    \\  -d, --dtd          read the internal DTD subset: resolve the entities it
    \\                     declares and supply the attribute defaults it gives
    \\  -w, --whitespace   keep whitespace-only text nodes, normally elided
    \\  -r, --raw          show text before entity decoding
    \\  -e, --html         resolve HTML named entities such as &mdash; too
    \\  -c, --count        print a tally of events by kind instead of the stream
    \\  -q, --quiet        check well-formedness only; print nothing
    \\  -s, --stream       read through a 64 KiB buffer instead of all at once;
    \\                     text longer than that is shown in pieces, and an
    \\                     error is placed by byte offset, not line and column
    \\  -h, --help         show this help
    \\
;

const max_document_bytes: usize = 256 * 1024 * 1024;

/// Text longer than this is elided; the dumper is for structure, not content.
const max_text_width: usize = 60;

const Options = struct {
    check: bool = false,
    feed: bool = false,
    whitespace: bool = false,
    raw: bool = false,
    /// Resolve HTML named references as well as the five XML predefines, which
    /// is what a feed's text almost always wants.
    html: bool = false,
    /// Read the internal subset of the document type rather than treating it
    /// as an opaque token.
    dtd: bool = false,
    count: bool = false,
    quiet: bool = false,
    stream: bool = false,
};

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [16 * 1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    // `zxml big.xml | head` closes the pipe under us. That is how the tool is
    // meant to be used, not a failure, so it must not surface as an error and
    // a stack trace the way any other write failure should.
    run(init, &stdout_file_writer.interface) catch |err| {
        if (err == error.WriteFailed) exitOnBrokenPipe(&stdout_file_writer);
        return err;
    };
}

fn run(init: std.process.Init, out: *Io.Writer) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    var paths: std.ArrayList([]const u8) = .empty;
    var options: Options = .{};

    for (args[@min(1, args.len)..]) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try out.writeAll(usage);
            try out.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--check")) {
            options.check = true;
        } else if (std.mem.eql(u8, arg, "--feed")) {
            options.feed = true;
            options.check = true;
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--whitespace")) {
            options.whitespace = true;
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--raw")) {
            options.raw = true;
        } else if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--html")) {
            options.html = true;
        } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--dtd")) {
            options.dtd = true;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--count")) {
            options.count = true;
        } else if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
            options.quiet = true;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--stream")) {
            options.stream = true;
        } else if (arg.len > 1 and arg[0] == '-' and !std.mem.eql(u8, arg, "-")) {
            std.log.err("unknown option: {s}", .{arg});
            std.process.exit(2);
        } else {
            try paths.append(arena, arg);
        }
    }

    if (paths.items.len == 0) {
        try out.writeAll(usage);
        try out.flush();
        std.process.exit(2);
    }
    // The report reads the document more than once, and the raw bytes beside
    // the transcoded ones; there is nothing to stream.
    if (options.stream and options.check) {
        std.log.err("--stream cannot be combined with --check or --feed", .{});
        std.process.exit(2);
    }

    // One unreadable or malformed document does not abandon the rest; the
    // exit status reports that something went wrong.
    var failed = false;
    for (paths.items) |path| {
        if (options.stream) {
            if (paths.items.len > 1 and !options.quiet) try out.print("{s}:\n", .{path});
            var at: u64 = 0;
            dumpFile(gpa, io, out, path, options, &at) catch |err| {
                failed = true;
                try out.flush();
                std.log.err("{s}: byte {d}: {t}", .{ path, at, err });
            };
            continue;
        }

        const raw = readDocument(gpa, io, path) catch |err| {
            failed = true;
            try out.flush();
            std.log.err("{s}: {t}", .{ path, err });
            continue;
        };
        defer gpa.free(raw);

        // Transcode up front, so offsets in diagnostics refer to what the
        // parser actually saw.
        const bytes = try xml.toUtf8(gpa, raw);
        defer if (bytes.ptr != raw.ptr) gpa.free(bytes);

        if (options.check) {
            const ok = try report(gpa, out, path, raw, bytes, options);
            if (!ok) failed = true;
            continue;
        }

        if (paths.items.len > 1 and !options.quiet) try out.print("{s}:\n", .{path});
        var diag: Diagnostic = .{};
        dump(gpa, out, bytes, options, &diag) catch |err| {
            failed = true;
            try out.flush();
            std.log.err("{s}:{d}:{d}: {t}", .{ path, diag.line, diag.column, err });
            continue;
        };
    }

    try out.flush();
    if (failed) std.process.exit(1);
}

/// Exits quietly when stdout was closed by a downstream reader, and reports
/// anything else as the write failure it is.
fn exitOnBrokenPipe(w: *Io.File.Writer) void {
    if (w.err) |err| {
        if (err == error.BrokenPipe) std.process.exit(0);
        std.log.err("stdout: {t}", .{err});
    }
    std.process.exit(1);
}

/// Writes the `--check` report. Returns false when the document has problems
/// worth a non-zero exit.
fn report(
    gpa: std.mem.Allocator,
    out: *Io.Writer,
    path: []const u8,
    raw: []const u8,
    document: []const u8,
    options: Options,
) !bool {
    const stats = try check.run(gpa, raw, document, options.dtd);

    if (!stats.well_formed) {
        const f = stats.failure.?;
        if (!options.quiet) {
            try out.print("{s}: not well-formed\n", .{path});
            try out.print("  {s}:{d}:{d}: {s}\n", .{ path, f.line, f.column, f.name });
        }
        return false;
    }

    // The feed profile only runs on a document already known well-formed.
    var feed_report: ?feeds.Report = null;
    defer if (feed_report) |fr| feeds.deinit(gpa, fr);
    if (options.feed) feed_report = try feeds.run(gpa, document);

    const feed_problems = if (feed_report) |fr| fr.problems.len else 0;
    const total = stats.problems() + feed_problems;

    if (options.quiet) return total == 0;

    try out.print("{s}: {s}\n", .{ path, if (total == 0) "ok" else "problems" });
    try out.print("  well-formed        yes\n", .{});
    try out.print("  encoding           {s}{s}\n", .{
        if (stats.encoding) |e| e.name() else "unknown (read as it is)",
        if (stats.transcoded) " (transcoded to UTF-8)" else "",
    });
    try out.print("  elements           {d}  (depth {d} / {d})\n", .{
        stats.elements, stats.max_depth, xml.max_depth,
    });
    try out.print("  attributes         max {d} / {d}", .{ stats.max_attributes, xml.max_attributes });
    if (stats.max_attributes_element.len > 0) {
        try out.print(" on <{s}>", .{stats.max_attributes_element});
    }
    try out.writeAll("\n");
    try out.print("  text nodes         {d}{s}\n", .{
        stats.text_nodes,
        if (stats.invalid_utf8 == 0) ", all valid UTF-8" else "",
    });
    if (stats.invalid_utf8 != 0) {
        try out.print("  invalid UTF-8      {d}  <- values that did not decode\n", .{stats.invalid_utf8});
    }
    if (stats.cdata_sections != 0) {
        try out.print("  cdata              {d} sections\n", .{stats.cdata_sections});
    }
    if (stats.comments != 0) try out.print("  comments           {d}\n", .{stats.comments});
    if (stats.processing_instructions != 0) {
        try out.print("  instructions       {d}\n", .{stats.processing_instructions});
    }
    if (stats.doctype) |d| {
        try out.print("  doctype            {s}\n", .{d.name});
        try out.print("  declarations       {d} {s}, {d} attribute {s}, {d} {s}, {d} {s}\n", .{
            d.elements,  plural(d.elements, "element", "elements"),
            d.attlists,  plural(d.attlists, "list", "lists"),
            d.entities,  plural(d.entities, "entity", "entities"),
            d.notations, plural(d.notations, "notation", "notations"),
        });
        if (d.defaults_supplied != 0) {
            try out.print("  attribute defaults {d} values supplied by the document type\n", .{
                d.defaults_supplied,
            });
        }
        if (d.incomplete) {
            // Not a problem with the document -- it is a limit of this parser,
            // which names an external subset and does not go and get it -- but
            // a reader comparing the counts above against the DTD needs it.
            try out.print("  external subset    named, not read; declarations incomplete\n", .{});
        }
    }
    if (stats.unresolved_entities != 0) {
        // Not a problem: almost always a double-escaped HTML payload.
        try out.print(
            "  entity refs        {d} unresolved in text (HTML names XML does not define)\n",
            .{stats.unresolved_entities},
        );
    }
    if (stats.policy_disagreements != 0) {
        try out.print(
            "  decoding           {d} text nodes differ between .lenient and .html\n",
            .{stats.policy_disagreements},
        );
    } else {
        try out.print("  decoding           .lenient and .html agree\n", .{});
    }

    if (feed_report) |fr| {
        try out.print("  document kind      {s}\n", .{fr.kind.label()});
        if (fr.kind != .unknown) {
            try out.print("  {s:<18} {d}\n", .{ containerLabel(fr.kind), fr.containers });
        }
        for (fr.problems) |problem| {
            try out.print("  {s}: {s}", .{ problem.context, problem.detail });
            try out.print("  (line {d})\n", .{problem.line});
        }
    }

    if (total != 0) try out.print("  {d} problem{s}\n", .{ total, if (total == 1) "" else "s" });
    return total == 0;
}

fn containerLabel(kind: feeds.Kind) []const u8 {
    return switch (kind) {
        .rss => "items",
        .atom => "entries",
        .opml => "outlines",
        .unknown => "containers",
    };
}

fn readDocument(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    var buffer: [64 * 1024]u8 = undefined;
    if (std.mem.eql(u8, path, "-")) {
        var reader = Io.File.stdin().readerStreaming(io, &buffer);
        return reader.interface.allocRemaining(gpa, .limited(max_document_bytes));
    }
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(gpa, .limited(max_document_bytes));
}

/// `dump`, reading the file a buffer at a time rather than into memory.
/// `at` is left at the offset of the event that failed, if one did.
fn dumpFile(
    gpa: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    path: []const u8,
    options: Options,
    at: *u64,
) !void {
    var buffer: [64 * 1024]u8 = undefined;
    const stdin = std.mem.eql(u8, path, "-");
    const file = if (stdin) Io.File.stdin() else try Io.Dir.cwd().openFile(io, path, .{});
    defer if (!stdin) file.close(io);
    var file_reader = if (stdin) file.readerStreaming(io, &buffer) else file.reader(io, &buffer);
    var reader: xml.StreamReader = .init(gpa, &file_reader.interface, .{ .dtd = options.dtd });
    defer reader.deinit();
    dumpEvents(out, &reader, options, at) catch |err| switch (err) {
        // The file reader holds what actually went wrong.
        error.ReadFailed => return file_reader.err orelse err,
        else => |e| return e,
    };
}

const Tally = struct {
    declaration: usize = 0,
    doctype: usize = 0,
    start_element: usize = 0,
    end_element: usize = 0,
    text: usize = 0,
    cdata: usize = 0,
    comment: usize = 0,
    pi: usize = 0,
};

fn dump(
    gpa: std.mem.Allocator,
    out: *Io.Writer,
    bytes: []const u8,
    options: Options,
    diag: ?*Diagnostic,
) !void {
    var reader: xml.Reader = if (options.dtd)
        .initDtd(gpa, bytes, .{})
    else
        .init(bytes);
    defer reader.deinit();
    var at: u64 = 0;
    dumpEvents(out, &reader, options, &at) catch |err| {
        if (diag) |d| {
            const loc = locate(bytes, @intCast(at));
            d.* = .{ .line = loc.line, .column = loc.column };
        }
        return err;
    };
}

/// Prints the events of either kind of reader. On an error, `at` is where the
/// failing construct began, which is what a reader wants pointed at.
fn dumpEvents(out: *Io.Writer, reader: anytype, options: Options, at: *u64) !void {
    const streaming = @TypeOf(reader) == *xml.StreamReader;
    var tally: Tally = .{};

    while (true) {
        // Captured before `next` can advance past it.
        at.* = reader.pos;
        const event = try reader.next();
        const depth = if (streaming) reader.depth() else reader.depth;

        switch (event) {
            .declaration => |d| {
                tally.declaration += 1;
                if (!options.quiet and !options.count) {
                    try indent(out, depth);
                    try out.writeAll("declaration");
                    if (d.version) |v| try out.print(" version=\"{s}\"", .{v});
                    if (d.encoding) |e| try out.print(" encoding=\"{s}\"", .{e});
                    if (d.standalone) |s| try out.print(" standalone=\"{s}\"", .{s});
                    try out.writeAll("\n");
                }
            },
            .doctype => |d| {
                tally.doctype += 1;
                if (!options.quiet and !options.count) {
                    try indent(out, depth);
                    try out.writeAll("doctype ");
                    try writeElided(out, d);
                    try out.writeAll("\n");
                    // What the declaration turned out to say, when it was read
                    // rather than passed along.
                    if (declarationsOf(reader)) |declarations| try writeDtd(out, declarations);
                }
            },
            .start_element => |e| {
                tally.start_element += 1;
                if (!options.quiet and !options.count) {
                    // A start tag belongs at its parent's indentation.
                    try indent(out, depth - 1);
                    try out.print("<{s}>", .{e.name});
                    if (e.self_closing) try out.writeAll(" (empty)");
                    for (e.attributes) |a| {
                        // A defaulted value is marked, because it is not in
                        // the document and looking for it there is a puzzle.
                        try out.print(" {s}{s}=", .{ a.name, if (a.defaulted) "(dtd)" else "" });
                        try writeElided(out, a.raw_value);
                    }
                    try out.writeAll("\n");
                }
            },
            .end_element => |name| {
                tally.end_element += 1;
                if (!options.quiet and !options.count) {
                    try indent(out, depth);
                    try out.print("</{s}>\n", .{name});
                }
            },
            .text => |t| {
                tally.text += 1;
                if (options.quiet or options.count) continue;
                // Indentation between elements is noise unless asked for.
                if (!options.whitespace and xml.isWhitespace(t)) continue;
                try indent(out, depth);
                try out.writeAll("text ");
                try writeText(out, t, options, reader.entityPolicy(basePolicy(options)));
                try out.writeAll("\n");
            },
            .cdata => |t| {
                tally.cdata += 1;
                if (!options.quiet and !options.count) {
                    try indent(out, depth);
                    try out.writeAll("cdata ");
                    try writeElided(out, t);
                    try out.writeAll("\n");
                }
            },
            .comment => |c| {
                tally.comment += 1;
                if (!options.quiet and !options.count) {
                    try indent(out, depth);
                    try out.writeAll("comment ");
                    try writeElided(out, c);
                    try out.writeAll("\n");
                }
            },
            .pi => |p| {
                tally.pi += 1;
                if (!options.quiet and !options.count) {
                    try indent(out, depth);
                    try out.print("pi {s} ", .{p.target});
                    try writeElided(out, p.data);
                    try out.writeAll("\n");
                }
            },
            .eof => break,
        }
    }

    if (options.count and !options.quiet) try writeTally(out, tally);
}

/// What the document type declared, from either kind of reader.
fn declarationsOf(reader: anytype) ?*const xml.Dtd {
    if (@TypeOf(reader) == *xml.StreamReader) return reader.dtd();
    return if (reader.dtd) |*declarations| declarations else null;
}

fn writeTally(out: *Io.Writer, tally: Tally) !void {
    inline for (@typeInfo(Tally).@"struct".field_names) |name| {
        const n = @field(tally, name);
        if (n != 0) try out.print("{d:>7}  {s}\n", .{ n, name });
    }
}

fn indent(out: *Io.Writer, depth: usize) !void {
    try out.splatByteAll(' ', depth * 2);
}

/// Writes text as a quoted, single-line, elided value. Entity decoding needs
/// an allocator, so `--raw` skips it and shows the source bytes.
fn writeText(out: *Io.Writer, text: []const u8, options: Options, policy: xml.EntityPolicy) !void {
    if (options.raw) {
        try out.writeAll("(raw) ");
        return writeElided(out, text);
    }
    var buf: [max_text_width * 4]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    // Decoding only shortens or slightly lengthens text; if it will not fit in
    // the scratch buffer it was going to be elided anyway, so show it raw.
    const decoded = xml.decodeAlloc(fixed.allocator(), text, policy, .text) catch
        return writeElided(out, text);
    return writeElided(out, decoded);
}

fn plural(n: usize, singular: []const u8, many: []const u8) []const u8 {
    return if (n == 1) singular else many;
}

fn basePolicy(options: Options) xml.EntityPolicy {
    return if (options.html) .html else .lenient;
}

/// A line per kind of declaration, under the doctype event that carried them.
fn writeDtd(out: *Io.Writer, declarations: *const xml.Dtd) !void {
    try out.print("  dtd root=\"{s}\"", .{declarations.name});
    if (declarations.external) |external| {
        if (external.public) |public| try out.print(" PUBLIC \"{s}\"", .{public});
        if (external.system) |system| try out.print(" SYSTEM \"{s}\"", .{system});
    }
    try out.writeAll("\n");

    const counts = .{
        .{ declarations.elements.count(), "element", "elements" },
        .{ declarations.attlists.count(), "attribute list", "attribute lists" },
        .{ declarations.general.count(), "entity", "entities" },
        .{ declarations.parameter.count(), "parameter entity", "parameter entities" },
        .{ declarations.notations.count(), "notation", "notations" },
    };
    inline for (counts) |entry| {
        const n, const singular, const many = entry;
        if (n != 0) try out.print("  dtd {d} {s}\n", .{ n, plural(n, singular, many) });
    }
    if (declarations.incomplete) {
        // Saying so matters: an external subset is named and not fetched, so
        // whatever it declares is missing from everything above.
        try out.writeAll("  dtd external subset not read; declarations incomplete\n");
    }
}

/// Writes a value in quotes, with control characters escaped so that one event
/// stays on one line, and long values cut short.
fn writeElided(out: *Io.Writer, value: []const u8) !void {
    try out.writeAll("\"");
    var written: usize = 0;
    for (value) |c| {
        if (written >= max_text_width) {
            try out.writeAll("\"…");
            return;
        }
        switch (c) {
            '\n' => {
                try out.writeAll("\\n");
                written += 2;
            },
            '\r' => {
                try out.writeAll("\\r");
                written += 2;
            },
            '\t' => {
                try out.writeAll("\\t");
                written += 2;
            },
            '"' => {
                try out.writeAll("\\\"");
                written += 2;
            },
            else => {
                try out.writeByte(c);
                written += 1;
            },
        }
    }
    try out.writeAll("\"");
}

/// Where a parse stopped, filled in when `dump` returns an error.
const Diagnostic = struct { line: usize = 0, column: usize = 0 };

const Location = struct { line: usize, column: usize };

/// Turns a byte offset into a 1-based line and column, counting UTF-8
/// continuation bytes as part of the character they belong to.
fn locate(bytes: []const u8, offset: usize) Location {
    var line: usize = 1;
    var column: usize = 1;
    for (bytes[0..@min(offset, bytes.len)]) |c| {
        if (c == '\n') {
            line += 1;
            column = 1;
        } else if (c & 0xC0 != 0x80) {
            column += 1;
        }
    }
    return .{ .line = line, .column = column };
}

// -- Tests -------------------------------------------------------------------

const testing = std.testing;

test {
    // Only what this file calls is compiled, and a test is never called, so
    // without this the tests in these two would never be built, let alone run.
    _ = check;
    _ = feeds;
}

test "locate maps offsets to line and column" {
    const doc = "<a>\n  <b/>\n</a>";
    try testing.expectEqual(Location{ .line = 1, .column = 1 }, locate(doc, 0));
    try testing.expectEqual(Location{ .line = 2, .column = 3 }, locate(doc, 6));
    try testing.expectEqual(Location{ .line = 3, .column = 1 }, locate(doc, 11));
    // Past the end clamps rather than reading out of bounds.
    try testing.expectEqual(Location{ .line = 3, .column = 5 }, locate(doc, 999));
}

test "locate counts characters, not UTF-8 bytes" {
    try testing.expectEqual(Location{ .line = 1, .column = 2 }, locate("\u{e9}x", 2));
}

test "elided values stay on one line" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeElided(&w, "a\nb\tc\"d");
    try testing.expectEqualStrings("\"a\\nb\\tc\\\"d\"", w.buffered());
}

test "long values are cut short" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const long: [200]u8 = @splat('x');
    const cut: [max_text_width]u8 = @splat('x');
    try writeElided(&w, &long);
    try testing.expectEqualStrings("\"" ++ cut ++ "\"…", w.buffered());
}

test "text is decoded unless raw is asked for" {
    var buf: [256]u8 = undefined;
    {
        var w: Io.Writer = .fixed(&buf);
        try writeText(&w, "a &amp; b", .{}, .lenient);
        try testing.expectEqualStrings("\"a & b\"", w.buffered());
    }
    {
        var w: Io.Writer = .fixed(&buf);
        try writeText(&w, "a &amp; b", .{ .raw = true }, .lenient);
        try testing.expectEqualStrings("(raw) \"a &amp; b\"", w.buffered());
    }
    {
        var w: Io.Writer = .fixed(&buf);
        try writeText(&w, "a &mdash; b", .{}, .lenient);
        try testing.expectEqualStrings("\"a &mdash; b\"", w.buffered());
    }
    {
        var w: Io.Writer = .fixed(&buf);
        try writeText(&w, "a &mdash; b", .{ .html = true }, .html);
        try testing.expectEqualStrings("\"a \u{2014} b\"", w.buffered());
    }
}

test "dumping a document with its declarations read" {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try dump(testing.allocator, &w,
        \\<!DOCTYPE note [
        \\<!ENTITY who "world">
        \\<!ATTLIST note lang CDATA "en">
        \\]>
        \\<note>hello &who;</note>
    , .{ .dtd = true }, null);
    try testing.expectEqualStrings(
        // The declaration itself is elided at the usual width -- any real one
        // is far too long to print -- which is exactly why the summary under
        // it is worth having.
        \\doctype "note [\n<!ENTITY who \"world\">\n<!ATTLIST note lang CDATA \""…
        \\  dtd root="note"
        \\  dtd 1 attribute list
        \\  dtd 1 entity
        \\<note> lang(dtd)="en"
        \\  text "hello world"
        \\</note>
        \\
    , w.buffered());
}

test "dumping a document" {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try dump(testing.allocator, &w,
        \\<?xml version="1.0"?>
        \\<root a="1">
        \\  <child/>
        \\  text &amp; more
        \\</root>
    , .{}, null);
    try testing.expectEqualStrings(
        \\declaration version="1.0"
        \\<root> a="1"
        \\  <child> (empty)
        \\  </child>
        \\  text "\n  text & more\n"
        \\</root>
        \\
    , w.buffered());
}

test "a malformed document reports an error" {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var diag: Diagnostic = .{};
    try testing.expectError(error.MismatchedEndTag, dump(testing.allocator, &w, "<a></b>", .{}, &diag));
    try testing.expectEqual(@as(usize, 1), diag.line);
    try testing.expectEqual(@as(usize, 4), diag.column);
}

test "counting events" {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try dump(testing.allocator, &w, "<a><b/><b/></a>", .{ .count = true }, null);
    try testing.expectEqualStrings(
        \\      3  start_element
        \\      3  end_element
        \\
    , w.buffered());
}

test "quiet checks well-formedness without printing" {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try dump(testing.allocator, &w, "<a><b/></a>", .{ .quiet = true }, null);
    try testing.expectEqualStrings("", w.buffered());
    try testing.expectError(error.UnexpectedEndTag, dump(testing.allocator, &w, "</a>", .{ .quiet = true }, null));
}
