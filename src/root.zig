//! Zig port of Go's `flag` package.
//!
//! The package exposes a self-contained `FlagSet` with Go-compatible flag
//! syntax, diagnostics, defaults and built-in scalar types. Every allocation
//! belongs to the set's allocator and is released by `FlagSet.deinit`.

const std = @import("std");

pub const flag = @import("flag.zig");
pub const parse = @import("parse.zig");

pub const FlagSet = flag.FlagSet;
pub const Flag = flag.Flag;
pub const Value = flag.Value;
pub const Error = flag.Error;
pub const ValueError = parse.ValueError;

test {
    _ = @import("parse.zig");
    _ = @import("flag.zig");
}
