// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie
//
// SPDX-License-Identifier: MIT

//! The optional feed profile behind `zxml --check --feed`.
//!
//! This is the one place in the package that knows what elements *mean*. It
//! belongs to the command-line tool rather than the library: `zxml` the module
//! stays a general XML parser with no opinion about RSS, and nothing here is
//! re-exported from `root.zig`.
//!
//! The checks are the required-element rules the three specifications state,
//! and nothing beyond them. A feed that omits an optional element is not
//! broken, and saying so would make the tool cry wolf on most of the web.

const std = @import("std");
const xml = @import("zxml");
const check = @import("check.zig");

pub const Kind = enum {
    /// RSS 2.0, root `<rss>`.
    rss,
    /// Atom (RFC 4287), root `<feed>`.
    atom,
    /// OPML 2.0, root `<opml>`.
    opml,
    /// Something else; the profile has nothing to say about it.
    unknown,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .rss => "RSS 2.0",
            .atom => "Atom",
            .opml => "OPML",
            .unknown => "unknown",
        };
    }
};

/// One thing the specification requires and the document does not have, or
/// has in a form it should not.
pub const Problem = struct {
    line: usize,
    /// The container the problem was found in, e.g. `channel` or `item 3`.
    context: []const u8,
    /// What is wrong, e.g. `missing <title>`.
    detail: []const u8,
};

pub const Report = struct {
    kind: Kind,
    /// `<item>` for RSS, `<entry>` for Atom, `<outline>` for OPML.
    containers: usize = 0,
    problems: []const Problem = &.{},
};

/// RSS 2.0 requires exactly these of a channel.
const rss_channel_required = [_][]const u8{ "title", "link", "description" };
/// RFC 4287 section 4.1.1: a feed must have an id, a title, and an updated.
const atom_feed_required = [_][]const u8{ "id", "title", "updated" };
/// RFC 4287 section 4.1.2, for an entry that is not a source-bearing stub.
const atom_entry_required = [_][]const u8{ "id", "title", "updated" };
/// OPML 2.0 requires a head and a body.
const opml_required = [_][]const u8{ "head", "body" };

/// Identifies a document from the local name of its root element.
pub fn detect(root: []const u8) Kind {
    const local = xml.localNameOf(root);
    if (std.mem.eql(u8, local, "rss")) return .rss;
    if (std.mem.eql(u8, local, "feed")) return .atom;
    if (std.mem.eql(u8, local, "opml")) return .opml;
    return .unknown;
}

/// Checks `document` against the profile for whatever it turns out to be.
/// The document must already be known well-formed; `check.run` does that.
pub fn run(gpa: std.mem.Allocator, document: []const u8) !Report {
    var r: xml.Reader = .init(document);
    const root = while (true) {
        switch (try r.next()) {
            .start_element => |e| break e.name,
            .eof => return .{ .kind = .unknown },
            else => {},
        }
    };

    const kind = detect(root);
    var problems: std.ArrayList(Problem) = .empty;
    var containers: usize = 0;

    switch (kind) {
        .unknown => {},
        .rss => try checkRss(gpa, &r, document, &problems, &containers),
        .atom => try checkAtom(gpa, &r, document, &problems, &containers, root),
        .opml => try checkOpml(gpa, &r, document, &problems, &containers),
    }

    return .{
        .kind = kind,
        .containers = containers,
        .problems = try problems.toOwnedSlice(gpa),
    };
}

pub fn deinit(gpa: std.mem.Allocator, report: Report) void {
    for (report.problems) |p| {
        gpa.free(p.context);
        gpa.free(p.detail);
    }
    gpa.free(report.problems);
}

/// Records which of `required` were seen inside one container, reporting each
/// that was not.
const Presence = struct {
    seen: [8]bool = @splat(false),
    required: []const []const u8,
    line: usize,

    fn note(p: *Presence, name: []const u8) void {
        const local = xml.localNameOf(name);
        for (p.required, 0..) |req, i| {
            if (std.mem.eql(u8, local, req)) p.seen[i] = true;
        }
    }

    fn report(
        p: Presence,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(Problem),
        context: []const u8,
    ) !void {
        for (p.required, 0..) |req, i| {
            if (p.seen[i]) continue;
            try out.append(gpa, .{
                .line = p.line,
                .context = try gpa.dupe(u8, context),
                .detail = try std.fmt.allocPrint(gpa, "missing <{s}>", .{req}),
            });
        }
    }
};

fn checkRss(
    gpa: std.mem.Allocator,
    r: *xml.Reader,
    document: []const u8,
    problems: *std.ArrayList(Problem),
    containers: *usize,
) !void {
    var channel: ?Presence = null;
    var item: ?Presence = null;
    var item_depth: usize = 0;
    var context_buf: [32]u8 = undefined;

    while (true) {
        const at = r.pos;
        const event = try r.next();
        switch (event) {
            .eof => break,
            .start_element => |e| {
                const local = xml.localNameOf(e.name);
                const line = check.locate(document, at).line;
                if (std.mem.eql(u8, local, "channel")) {
                    channel = .{ .required = &rss_channel_required, .line = line };
                } else if (std.mem.eql(u8, local, "item")) {
                    containers.* += 1;
                    item_depth = r.depth;
                    // An item must carry a title or a description; the rest
                    // of RSS 2.0 leaves everything optional.
                    item = .{ .required = &.{}, .line = line };
                    if (channel) |*c| c.note(e.name);
                } else if (item != null and r.depth == item_depth + 1) {
                    if (item) |*i| i.note(e.name);
                    if (std.mem.eql(u8, local, "title") or
                        std.mem.eql(u8, local, "description"))
                    {
                        if (item) |*i| i.seen[7] = true;
                    }
                    if (std.mem.eql(u8, local, "pubDate")) {
                        const text = try r.trimmedTextAlloc(gpa, .lenient);
                        defer gpa.free(text);
                        if (!looksLikeRfc822(text)) {
                            const ctx = try std.fmt.bufPrint(
                                &context_buf,
                                "item {d}",
                                .{containers.*},
                            );
                            try problems.append(gpa, .{
                                .line = line,
                                .context = try gpa.dupe(u8, ctx),
                                .detail = try std.fmt.allocPrint(
                                    gpa,
                                    "pubDate is not RFC 822: \"{s}\"",
                                    .{text},
                                ),
                            });
                        }
                    }
                } else if (channel) |*c| {
                    if (r.depth == 3) c.note(e.name);
                }
            },
            .end_element => {
                if (item != null and r.depth < item_depth) {
                    const i = item.?;
                    if (!i.seen[7]) {
                        const ctx = try std.fmt.bufPrint(&context_buf, "item {d}", .{containers.*});
                        try problems.append(gpa, .{
                            .line = i.line,
                            .context = try gpa.dupe(u8, ctx),
                            .detail = try gpa.dupe(u8, "has neither <title> nor <description>"),
                        });
                    }
                    item = null;
                }
            },
            else => {},
        }
    }

    if (channel) |c| try c.report(gpa, problems, "channel");
}

fn checkAtom(
    gpa: std.mem.Allocator,
    r: *xml.Reader,
    document: []const u8,
    problems: *std.ArrayList(Problem),
    containers: *usize,
    root: []const u8,
) !void {
    _ = root;
    var feed: Presence = .{ .required = &atom_feed_required, .line = 1 };
    var entry: ?Presence = null;
    var entry_depth: usize = 0;
    var context_buf: [32]u8 = undefined;

    while (true) {
        const at = r.pos;
        switch (try r.next()) {
            .eof => break,
            .start_element => |e| {
                const local = xml.localNameOf(e.name);
                const line = check.locate(document, at).line;
                if (std.mem.eql(u8, local, "entry")) {
                    containers.* += 1;
                    entry_depth = r.depth;
                    entry = .{ .required = &atom_entry_required, .line = line };
                } else if (entry != null and r.depth == entry_depth + 1) {
                    if (entry) |*en| en.note(e.name);
                } else if (r.depth == 2) {
                    feed.note(e.name);
                }
            },
            .end_element => {
                if (entry != null and r.depth < entry_depth) {
                    const ctx = try std.fmt.bufPrint(&context_buf, "entry {d}", .{containers.*});
                    try entry.?.report(gpa, problems, ctx);
                    entry = null;
                }
            },
            else => {},
        }
    }

    try feed.report(gpa, problems, "feed");
}

fn checkOpml(
    gpa: std.mem.Allocator,
    r: *xml.Reader,
    document: []const u8,
    problems: *std.ArrayList(Problem),
    containers: *usize,
) !void {
    var opml: Presence = .{ .required = &opml_required, .line = 1 };

    while (true) {
        const at = r.pos;
        switch (try r.next()) {
            .eof => break,
            .start_element => |e| {
                const local = xml.localNameOf(e.name);
                if (r.depth == 2) opml.note(e.name);
                if (std.mem.eql(u8, local, "outline")) {
                    containers.* += 1;
                    // OPML 2.0: "text" is the only required attribute.
                    if (e.attr("text") == null) {
                        try problems.append(gpa, .{
                            .line = check.locate(document, at).line,
                            .context = try std.fmt.allocPrint(gpa, "outline {d}", .{containers.*}),
                            .detail = try gpa.dupe(u8, "missing text attribute"),
                        });
                    }
                }
            },
            else => {},
        }
    }

    try opml.report(gpa, problems, "opml");
}

/// A shape test for RFC 822 dates, enough to catch the common error of an
/// ISO-8601 timestamp in a pubDate without reimplementing a date parser.
pub fn looksLikeRfc822(text: []const u8) bool {
    const months = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    var it = std.mem.tokenizeAny(u8, text, " \t,");
    var token = it.next() orelse return false;
    if (!std.ascii.isDigit(token[0])) token = it.next() orelse return false;
    _ = std.fmt.parseUnsigned(u8, token, 10) catch return false;

    const month = it.next() orelse return false;
    if (month.len < 3) return false;
    for (months) |m| {
        if (std.ascii.eqlIgnoreCase(month[0..3], m)) break;
    } else return false;

    const year = it.next() orelse return false;
    _ = std.fmt.parseUnsigned(u16, year, 10) catch return false;

    const time = it.next() orelse return false;
    return std.mem.indexOfScalar(u8, time, ':') != null;
}

// -- Tests -------------------------------------------------------------------

const testing = std.testing;

test "detection" {
    try testing.expectEqual(Kind.rss, detect("rss"));
    try testing.expectEqual(Kind.atom, detect("feed"));
    try testing.expectEqual(Kind.opml, detect("opml"));
    try testing.expectEqual(Kind.rss, detect("nzb:rss"));
    try testing.expectEqual(Kind.unknown, detect("nzb"));
}

test "a complete RSS channel passes" {
    const gpa = testing.allocator;
    const report = try run(gpa,
        \\<rss version="2.0"><channel>
        \\<title>T</title><link>https://e.com/</link><description>D</description>
        \\<item><title>One</title><pubDate>Sun, 06 Apr 2014 12:30:45 +0000</pubDate></item>
        \\<item><description>Two</description></item>
        \\</channel></rss>
    );
    defer deinit(gpa, report);
    try testing.expectEqual(Kind.rss, report.kind);
    try testing.expectEqual(@as(usize, 2), report.containers);
    try testing.expectEqual(@as(usize, 0), report.problems.len);
}

test "a channel missing required elements" {
    const gpa = testing.allocator;
    const report = try run(gpa, "<rss version=\"2.0\"><channel><title>T</title></channel></rss>");
    defer deinit(gpa, report);
    try testing.expectEqual(@as(usize, 2), report.problems.len);
    try testing.expectEqualStrings("channel", report.problems[0].context);
    try testing.expectEqualStrings("missing <link>", report.problems[0].detail);
    try testing.expectEqualStrings("missing <description>", report.problems[1].detail);
}

test "an item with neither title nor description" {
    const gpa = testing.allocator;
    const report = try run(gpa,
        \\<rss><channel><title>T</title><link>L</link><description>D</description>
        \\<item><guid>x</guid></item>
        \\</channel></rss>
    );
    defer deinit(gpa, report);
    try testing.expectEqual(@as(usize, 1), report.problems.len);
    try testing.expectEqualStrings("item 1", report.problems[0].context);
    try testing.expectEqualStrings(
        "has neither <title> nor <description>",
        report.problems[0].detail,
    );
}

test "an ISO-8601 pubDate is caught" {
    const gpa = testing.allocator;
    const report = try run(gpa,
        \\<rss><channel><title>T</title><link>L</link><description>D</description>
        \\<item><title>One</title><pubDate>2026-08-30T12:00:00Z</pubDate></item>
        \\</channel></rss>
    );
    defer deinit(gpa, report);
    try testing.expectEqual(@as(usize, 1), report.problems.len);
    try testing.expect(std.mem.startsWith(u8, report.problems[0].detail, "pubDate is not RFC 822"));
    try testing.expectEqual(@as(usize, 2), report.problems[0].line);
}

test "Atom required elements, on the feed and on each entry" {
    const gpa = testing.allocator;
    const report = try run(gpa,
        \\<feed xmlns="http://www.w3.org/2005/Atom">
        \\<title>T</title><id>urn:x</id><updated>2026-08-30T12:00:00Z</updated>
        \\<entry><title>One</title><id>urn:1</id><updated>2026-08-30T12:00:00Z</updated></entry>
        \\<entry><title>Two</title></entry>
        \\</feed>
    );
    defer deinit(gpa, report);
    try testing.expectEqual(Kind.atom, report.kind);
    try testing.expectEqual(@as(usize, 2), report.containers);
    try testing.expectEqual(@as(usize, 2), report.problems.len);
    try testing.expectEqualStrings("entry 2", report.problems[0].context);
    try testing.expectEqualStrings("missing <id>", report.problems[0].detail);
    try testing.expectEqualStrings("missing <updated>", report.problems[1].detail);
}

test "an Atom feed missing its own id" {
    const gpa = testing.allocator;
    const report = try run(
        gpa,
        "<feed xmlns=\"http://www.w3.org/2005/Atom\"><title>T</title>" ++
            "<updated>2026-08-30T12:00:00Z</updated></feed>",
    );
    defer deinit(gpa, report);
    try testing.expectEqual(@as(usize, 1), report.problems.len);
    try testing.expectEqualStrings("feed", report.problems[0].context);
    try testing.expectEqualStrings("missing <id>", report.problems[0].detail);
}

test "OPML head, body, and outline text" {
    const gpa = testing.allocator;
    const good = try run(gpa,
        \\<opml version="2.0"><head><title>T</title></head>
        \\<body><outline text="A"><outline text="B"/></outline></body></opml>
    );
    defer deinit(gpa, good);
    try testing.expectEqual(Kind.opml, good.kind);
    try testing.expectEqual(@as(usize, 2), good.containers);
    try testing.expectEqual(@as(usize, 0), good.problems.len);

    const bad = try run(gpa, "<opml version=\"2.0\"><body><outline url=\"u\"/></body></opml>");
    defer deinit(gpa, bad);
    try testing.expectEqual(@as(usize, 2), bad.problems.len);
    try testing.expectEqualStrings("outline 1", bad.problems[0].context);
    try testing.expectEqualStrings("missing text attribute", bad.problems[0].detail);
    try testing.expectEqualStrings("missing <head>", bad.problems[1].detail);
}

test "a document that is not a feed gets no opinion" {
    const gpa = testing.allocator;
    const report = try run(gpa, "<nzb><file subject=\"x\"/></nzb>");
    defer deinit(gpa, report);
    try testing.expectEqual(Kind.unknown, report.kind);
    try testing.expectEqual(@as(usize, 0), report.problems.len);
}

test "RFC 822 shape test" {
    try testing.expect(looksLikeRfc822("Sun, 06 Apr 2014 12:30:45 +0000"));
    try testing.expect(looksLikeRfc822("06 Apr 2014 12:30:45 GMT"));
    try testing.expect(!looksLikeRfc822("2026-08-30T12:00:00Z"));
    try testing.expect(!looksLikeRfc822(""));
    try testing.expect(!looksLikeRfc822("Sun, 06 Foo 2014 12:30:45 +0000"));
    try testing.expect(!looksLikeRfc822("Sun, 06 Apr 2014"));
}
