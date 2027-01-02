pub const summary = "Deterministic password generator";

pub const cli_description = "" ++
    "The same name, master password and site name always produce the same " ++
    "password, so there is nothing to store or sync." ++
    "";

pub const Argument = struct {
    name: []const u8,
    description: []const u8,
};

pub const arguments = [_]Argument{
    .{
        .name = "name",
        .description = "Your name, used to derive the passwords",
    },
    .{
        .name = "sitename...",
        .description = "One or more sites to generate passwords for",
    },
};

pub const Flag = struct {
    short: ?u8 = null,
    long: []const u8,
    takes_value: bool,
    cli_description: []const u8,
};

pub const flags = [_]Flag{
    .{
        .short = 'c',
        .long = "counter",
        .takes_value = true,
        .cli_description = "" ++
            "Counter used to derive a different password for " ++
            "the same site, e.g. after a reset or breach\n " ++
            "(0-4294967295, default: 0)",
    },
    .{
        .short = 'w',
        .long = "word-count",
        .takes_value = true,
        .cli_description = "" ++
            "Number of words in the generated password\n " ++
            "(6-12, default: $DICEDENCE_WORD_COUNT or 8)",
    },
    .{
        .short = 'C',
        .long = "copy-to-clipboard",
        .takes_value = false,
        .cli_description = "" ++
            "Copy passwords to the clipboard instead of " ++
            "printing them, one per line",
    },
    .{
        .short = 'h',
        .long = "help",
        .takes_value = false,
        .cli_description = "Show this help and exit",
    },
    .{
        .long = "version",
        .takes_value = false,
        .cli_description = "Show version information and exit",
    },
};
