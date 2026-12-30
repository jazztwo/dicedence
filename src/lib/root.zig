pub const id = "org.dicedence";

pub const key_size = Blake3.key_length;
pub const minimum_word_count = 6;
pub const maximum_word_count = 12;
pub const minimum_password_count = 6;

pub const ValidatePasswordError = error{ PasswordTooShort, InvalidCharacter, EndOfStream } ||
    @typeInfo(@typeInfo(@TypeOf(std.unicode.utf8ByteSequenceLength)).@"fn".return_type.?).error_union.error_set;

pub fn validatePassword(p_str: []const u8) ValidatePasswordError!void {
    if (std.mem.trim(u8, p_str, &std.ascii.whitespace).len == 0) {
        return error.PasswordTooShort;
    }

    var count: usize = 0;
    var fixed_reader: std.Io.Reader = .fixed(p_str);

    while (true) {
        const b = fixed_reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => unreachable,
        };
        const seq_length = try std.unicode.utf8ByteSequenceLength(b);

        switch (seq_length) {
            0 => unreachable,
            1 => {},
            else => {
                fixed_reader.discardAll(seq_length) catch |err| switch (err) {
                    error.ReadFailed => unreachable,
                    error.EndOfStream => return error.EndOfStream,
                };
                count += 1;
                continue;
            },
        }

        if (!std.ascii.isPrint(b)) {
            return error.InvalidCharacter;
        }
        fixed_reader.toss(1);
        count += 1;
    }
    if (count < minimum_password_count) {
        return error.PasswordTooShort;
    }
}

pub const GenerateKeyError = error{EmptyName} || ValidatePasswordError ||
    std.mem.Allocator.Error ||
    std.crypto.pwhash.KdfError;

pub fn generateKey(
    gpa: std.mem.Allocator,
    io: std.Io,
    p_name: []const u8,
    p_password: []const u8,
) GenerateKeyError![key_size]u8 {
    {
        const trimmed = std.mem.trim(u8, p_name, &std.ascii.whitespace);
        if (trimmed.len == 0) return error.EmptyName;
    }

    try validatePassword(p_password);

    const salt = try generateSalt(gpa, p_name);
    defer gpa.free(salt);

    var hashed_salt: [32]u8 = undefined;
    Blake3.hash(salt, &hashed_salt, .{});

    var key: [key_size]u8 = undefined;

    try std.crypto.pwhash.argon2.kdf(
        gpa,
        &key,
        p_password,
        &hashed_salt,
        .interactive_2id,
        .argon2id,
        io,
    );

    return key;
}

pub const GeneratePassphrasesError = error{
    EmptySitename,
    InvalidWordCount,
} || std.mem.Allocator.Error || std.Io.Writer.Error;

pub fn generatePassphrases(
    gpa: std.mem.Allocator,
    p_sitename: []const u8,
    p_counter: u32,
    p_word_count: u8,
    p_key: [key_size]u8,
) GeneratePassphrasesError![]u8 {
    if (std.mem.trim(u8, p_sitename, &std.ascii.whitespace).len == 0) {
        return error.EmptySitename;
    }
    if (p_word_count < minimum_word_count or p_word_count > maximum_word_count) {
        return error.InvalidWordCount;
    }

    const preseed = try generatePreseed(gpa, p_sitename, p_counter);
    defer gpa.free(preseed);

    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    Blake3.hash(preseed, &seed, .{ .key = p_key });

    var csprng: std.Random.DefaultCsprng = .init(seed);
    const rng = csprng.random();

    var allocating: std.Io.Writer.Allocating = .init(gpa);
    defer allocating.deinit();

    try allocating.writer.writeByte(rng.intRangeAtMost(u8, 0x30, 0x39));

    for (0..p_word_count) |_| {
        const random_wordlist_index = rng.intRangeLessThan(usize, 0, wordlist.len);
        const word = wordlist[random_wordlist_index];

        try allocating.writer.writeByte(std.ascii.toUpper(word[0]));
        try allocating.writer.writeAll(word[1..]);
        try allocating.writer.writeByte(' ');
    }

    // Remove the trailing space.
    allocating.writer.undo(1);

    const random_symbol_index = rng.intRangeLessThan(usize, 0, symbols.len);
    try allocating.writer.writeByte(symbols[random_symbol_index]);

    return allocating.toOwnedSlice();
}

fn generateSalt(gpa: std.mem.Allocator, p_name: []const u8) std.mem.Allocator.Error![]u8 {
    return gpa.print(id ++ "{d:0>10}{s}", .{ p_name.len, p_name });
}

test "generate salt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var salt = try generateSalt(gpa, "Alice");
    try testing.expectEqualStrings(
        id ++
            "0000000005" ++
            "Alice",
        salt,
    );

    salt = try generateSalt(gpa, "");
    try testing.expectEqualStrings(
        id ++ "0000000000",
        salt,
    );
}

fn generatePreseed(
    gpa: std.mem.Allocator,
    p_sitename: []const u8,
    p_counter: u32,
) std.mem.Allocator.Error![]u8 {
    return gpa.print(id ++ "{d:0>10}{d:0>10}{s}", .{ p_counter, p_sitename.len, p_sitename });
}

test "generate preseed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var preseed = try generatePreseed(gpa, "example.com", 123);
    try testing.expectEqualStrings(
        id ++
            "0000000123" ++
            "0000000011" ++
            "example.com",
        preseed,
    );

    preseed = try generatePreseed(gpa, "", 0);
    try testing.expectEqualStrings(
        id ++
            "0000000000" ++
            "0000000000",
        preseed,
    );
}

const symbols = block: {
    var temp: [128]u8 = undefined;
    var x: usize = 0;

    for (0x21..0x30) |b| {
        temp[x] = b;
        x += 1;
    }
    for (0x3a..0x41) |b| {
        temp[x] = b;
        x += 1;
    }
    for (0x5b..0x61) |b| {
        temp[x] = b;
        x += 1;
    }
    for (0x7b..0x7f) |b| {
        temp[x] = b;
        x += 1;
    }
    break :block temp[0..x].*;
};

test "validatePassword" {
    try validatePassword("    いちにさん    ");

    try testing.expectError(
        ValidatePasswordError.PasswordTooShort,
        validatePassword("                                      "),
    );

    try testing.expectError(
        ValidatePasswordError.PasswordTooShort,
        validatePassword("ĀĀĀĀĀ"),
    );
}

test "generateKey" {
    try testing.expectError(
        GenerateKeyError.EmptyName,
        generateKey(
            undefined,
            undefined,
            "   ",
            undefined,
        ),
    );

    for ([_][]const u8{ "    ", "いちにさん" }) |password| {
        try testing.expectError(
            GenerateKeyError.PasswordTooShort,
            generateKey(
                undefined,
                undefined,
                "valid input",
                password,
            ),
        );
    }
}

test "generatePassphrases" {
    try testing.expectError(
        GeneratePassphrasesError.EmptySitename,
        generatePassphrases(
            undefined,
            "   ",
            undefined,
            undefined,
            undefined,
        ),
    );

    for ([_]u8{ 1, 200 }) |number| {
        try testing.expectError(
            GeneratePassphrasesError.InvalidWordCount,
            generatePassphrases(
                undefined,
                "example.com",
                undefined,
                number,
                undefined,
            ),
        );
    }

    const gpa = testing.allocator;
    var key: [key_size]u8 = undefined;
    @memset(&key, 0);

    gpa.free(try generatePassphrases(gpa, "My Site", std.math.maxInt(u32), 12, key));
}

test "fuzz: validatePassword" {
    try testing.fuzz({}, fuzzValidatePassword, .{});
}

fn fuzzValidatePassword(_: void, smith: *testing.Smith) anyerror!void {
    const gpa = testing.allocator;

    var allocating: std.Io.Writer.Allocating = .init(gpa);
    defer allocating.deinit();

    var random: std.Random.DefaultPrng = .init(@bitCast(std.Io.Clock.real.now(testing.io).toMicroseconds()));
    const rng = random.random();

    while (!smith.eos()) {
        defer _ = allocating.writer.consumeAll();

        const length = smith.valueRangeAtMost(u32, 6, 512);

        for (0..1024) |_| {
            const byte = rng.int(u8);

            if (std.ascii.isPrint(byte) and !std.ascii.isWhitespace(byte)) {
                try allocating.writer.writeByte(byte);

                if (allocating.writer.end == length) {
                    break;
                }
            }
        }

        try validatePassword(allocating.writer.buffered());
    }
}
const Blake3 = std.crypto.hash.Blake3;
const std = @import("std");
const testing = std.testing;
const wordlist = @import("wordlist.zig").wordlist;
