// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The handlers, one file per section of the standard.
//!
//! These are internal: `Decoder` and `Encoder` are what a caller drives, and
//! a handler on its own has no idea what to do about an error, which is the
//! caller's choice rather than the encoding's.

pub const big5 = @import("codecs/big5.zig");
pub const ebcdic = @import("codecs/ebcdic.zig");
pub const euc_jp = @import("codecs/euc_jp.zig");
pub const euc_kr = @import("codecs/euc_kr.zig");
pub const gb18030 = @import("codecs/gb18030.zig");
pub const iso_2022_jp = @import("codecs/iso_2022_jp.zig");
pub const replacement = @import("codecs/replacement.zig");
pub const shift_jis = @import("codecs/shift_jis.zig");
pub const single_byte = @import("codecs/single_byte.zig");
pub const utf16 = @import("codecs/utf16.zig");
pub const utf8 = @import("codecs/utf8.zig");
pub const x_user_defined = @import("codecs/x_user_defined.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
