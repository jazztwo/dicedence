// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie
//
// SPDX-License-Identifier: MIT

//! The XML-level check battery behind `zxml --check`.
//!
//! Everything here is vocabulary-agnostic: it asks whether a document is
//! well-formed, whether it says what encoding it is in and is really in it,
//! whether decoding produces valid UTF-8, and how much headroom it leaves
//! against the parser's structural limits. What the elements *mean* is the
//! business of `feeds.zig`, not of this file.

const std = @import("std");
const xml = @import("zxml");

pub const Stats = struct {
    well_formed: bool = true,
    /// Set when `well_formed` is false.
    failure: ?Failure = null,

    /// What the document is in, by `xml.sniffEncoding`: null when it declares
    /// an encoding the Encoding Standard does not know.
    encoding: ?xml.Encoding = .utf8,
    /// Whether the bytes had to be transcoded to reach UTF-8.
    transcoded: bool = false,

    elements: usize = 0,
    max_depth: usize = 0,
    max_attributes: usize = 0,
    /// The element carrying `max_attributes`; borrows from the document.
    max_attributes_element: []const u8 = "",

    text_nodes: usize = 0,
    cdata_sections: usize = 0,
    comments: usize = 0,
    processing_instructions: usize = 0,

    /// Text or attribute values that did not decode to valid UTF-8.
    invalid_utf8: usize = 0,
    /// Named entity references left in decoded text — HTML names such as
    /// `&mdash;` that XML does not define. Not an error: they are usually a
    /// double-escaped HTML payload, which belongs to whatever renders it.
    unresolved_entities: usize = 0,
    /// Text nodes that decode differently under `.lenient` and `.html`.
    policy_disagreements: usize = 0,

    /// What the `<!DOCTYPE>` declared, when `--dtd` asked for it to be read.
    doctype: ?Doctype = null,

    pub const Doctype = struct {
        /// The element the document type names; borrows from the document.
        name: []const u8,
        /// True when an external subset was named, and so not read.
        incomplete: bool,
        system: ?[]const u8,
        public: ?[]const u8,
        elements: usize,
        attlists: usize,
        entities: usize,
        notations: usize,
        /// Attribute values supplied by an `<!ATTLIST>` default rather than
        /// written in a start tag.
        defaults_supplied: usize = 0,
    };

    pub const Failure = struct {
        line: usize,
        column: usize,
        name: []const u8,
    };

    /// Problems worth a non-zero exit: anything that means the document
    /// cannot be consumed correctly. Unresolved HTML entities do not count.
    pub fn problems(s: Stats) usize {
        var n: usize = 0;
        if (!s.well_formed) n += 1;
        n += s.invalid_utf8;
        n += s.policy_disagreements;
        return n;
    }
};

/// Runs the battery. `original` is the document as it arrived, `document` the
/// same after `xml.toUtf8`; passing both is what lets the report say whether
/// transcoding happened.
pub fn run(
    gpa: std.mem.Allocator,
    original: []const u8,
    document: []const u8,
    read_dtd: bool,
) (xml.Error || std.mem.Allocator.Error)!Stats {
    var stats: Stats = .{
        .encoding = xml.sniffEncoding(original),
        .transcoded = original.ptr != document.ptr,
    };

    // Both readers get the declarations, so that what they disagree about is
    // still only the entity policy.
    var lenient: xml.Reader = if (read_dtd) .initDtd(gpa, document, .{}) else .init(document);
    defer lenient.deinit();
    var as_html: xml.Reader = if (read_dtd) .initDtd(gpa, document, .{}) else .init(document);
    defer as_html.deinit();
    var start: usize = 0;

    while (true) {
        const at = start;
        const event = lenient.next() catch |err| {
            const loc = locate(document, at);
            stats.well_formed = false;
            stats.failure = .{ .line = loc.line, .column = loc.column, .name = @errorName(err) };
            return stats;
        };
        // The second reader walks in lock step; it cannot fail where the
        // first did not, since only the entity policy differs.
        const html_event = as_html.next() catch unreachable;
        start = lenient.pos;

        stats.max_depth = @max(stats.max_depth, lenient.depth);
        switch (event) {
            .eof => break,
            .comment => stats.comments += 1,
            .pi => stats.processing_instructions += 1,
            .cdata => |c| {
                stats.cdata_sections += 1;
                if (!std.unicode.utf8ValidateSlice(c)) stats.invalid_utf8 += 1;
            },
            .doctype => if (lenient.dtd) |*d| {
                stats.doctype = .{
                    .name = d.name,
                    .incomplete = d.incomplete,
                    .system = if (d.external) |x| x.system else null,
                    .public = if (d.external) |x| x.public else null,
                    .elements = d.elements.count(),
                    .attlists = d.attlists.count(),
                    .entities = d.general.count() + d.parameter.count(),
                    .notations = d.notations.count(),
                };
            },
            .start_element => |e| {
                stats.elements += 1;
                if (e.attributes.len > stats.max_attributes) {
                    stats.max_attributes = e.attributes.len;
                    stats.max_attributes_element = e.name;
                }
                if (stats.doctype) |*d| {
                    for (e.attributes) |a| {
                        if (a.defaulted) d.defaults_supplied += 1;
                    }
                }
                for (e.attributes) |a| {
                    const decoded = try xml.decodeAlloc(gpa, a.raw_value, lenient.entityPolicy(.lenient), .attribute);
                    defer gpa.free(decoded);
                    if (!std.unicode.utf8ValidateSlice(decoded)) stats.invalid_utf8 += 1;
                }
            },
            .text => |t| {
                stats.text_nodes += 1;
                const decoded = try xml.decodeAlloc(gpa, t, lenient.entityPolicy(.lenient), .text);
                defer gpa.free(decoded);
                if (!std.unicode.utf8ValidateSlice(decoded)) stats.invalid_utf8 += 1;
                stats.unresolved_entities += countNamedReferences(decoded);

                const html_decoded = try xml.decodeAlloc(gpa, html_event.text, as_html.entityPolicy(.html), .text);
                defer gpa.free(html_decoded);
                if (!std.mem.eql(u8, decoded, html_decoded)) stats.policy_disagreements += 1;
            },
            else => {},
        }
    }

    return stats;
}

/// Counts `&name;` runs, which after decoding can only be references the XML
/// entity set does not define.
fn countNamedReferences(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '&')) |at| {
        i = at + 1;
        const semi = std.mem.indexOfScalarPos(u8, s, i, ';') orelse break;
        if (semi == i or semi - i > 12) continue;
        for (s[i..semi]) |c| {
            if (!std.ascii.isAlphabetic(c)) break;
        } else n += 1;
    }
    return n;
}

pub const Location = struct { line: usize, column: usize };

/// Turns a byte offset into a 1-based line and column, counting UTF-8
/// continuation bytes as part of the character they belong to.
pub fn locate(bytes: []const u8, offset: usize) Location {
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

fn check(document: []const u8) !Stats {
    return run(testing.allocator, document, document, false);
}

test "a clean document" {
    const s = try check(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<rss version="2.0"><channel><title>Hi</title></channel></rss>
    );
    try testing.expect(s.well_formed);
    try testing.expectEqual(@as(usize, 3), s.elements);
    try testing.expectEqual(@as(usize, 3), s.max_depth);
    try testing.expectEqual(@as(usize, 1), s.max_attributes);
    try testing.expectEqualStrings("rss", s.max_attributes_element);
    try testing.expectEqual(@as(usize, 0), s.problems());
}

test "a malformed document reports where it stopped" {
    const s = try check("<a>\n  <b>\n</a>");
    try testing.expect(!s.well_formed);
    try testing.expectEqualStrings("MismatchedEndTag", s.failure.?.name);
    try testing.expectEqual(@as(usize, 3), s.failure.?.line);
    try testing.expectEqual(@as(usize, 1), s.problems());
}

test "unresolved HTML entities are counted but are not problems" {
    const s = try check("<a>Dave &amp;mdash; Adam</a>");
    try testing.expect(s.well_formed);
    try testing.expectEqual(@as(usize, 1), s.unresolved_entities);
    try testing.expectEqual(@as(usize, 0), s.problems());
}

test "CDATA entities are not counted, being the HTML layer's business" {
    const s = try check("<a><![CDATA[Dave &mdash; Adam]]></a>");
    try testing.expectEqual(@as(usize, 1), s.cdata_sections);
    try testing.expectEqual(@as(usize, 0), s.unresolved_entities);
}

test "a policy disagreement is a problem" {
    // `&mdash;` in text decodes differently under .html, so a consumer's
    // choice of policy changes what they read.
    const s = try check("<a>Dave &mdash; Adam</a>");
    try testing.expectEqual(@as(usize, 1), s.policy_disagreements);
    try testing.expectEqual(@as(usize, 1), s.problems());
}

test "encoding is reported, and transcoding noticed" {
    const gpa = testing.allocator;
    const latin1 = "<?xml version=\"1.0\" encoding=\"iso-8859-1\"?><a>caf\xE9</a>";
    const utf8 = try xml.toUtf8(gpa, latin1);
    defer if (utf8.ptr != latin1.ptr) gpa.free(utf8);
    const s = try run(gpa, latin1, utf8, false);
    try testing.expectEqual(@as(?xml.Encoding, .windows_1252), s.encoding);
    try testing.expect(s.transcoded);
    try testing.expectEqual(@as(usize, 0), s.invalid_utf8);
}

test "counts of the quieter event kinds" {
    const s = try check("<!-- one --><?pi data?><a><!-- two --><![CDATA[x]]></a>");
    try testing.expectEqual(@as(usize, 2), s.comments);
    try testing.expectEqual(@as(usize, 1), s.processing_instructions);
    try testing.expectEqual(@as(usize, 1), s.cdata_sections);
}
