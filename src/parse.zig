//! Go-compatible scalar parsing and formatting used by `flagz`.
//!
//! This module intentionally follows the observable rules of Go's
//! `strconv.ParseBool`, `strconv.ParseInt`, `strconv.ParseUint`,
//! `strconv.ParseFloat`, `strconv.FormatFloat(..., 'g', -1, 64)`,
//! `time.ParseDuration`, and `time.Duration.String`. Float parsing also accepts
//! Zig forms (signed `nan` and hexadecimal floats without a `p` exponent).
//! Errors are normalized to the small `ValueError` set used by flag values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const ValueError = error{
    InvalidValue,
    OutOfRange,
    OutOfMemory,
};

/// The largest magnitude permitted in a duration: 1 << 63.
const duration_limit: u64 = @as(u64, 1) << 63;
const max_i64: u64 = @as(u64, 1) << 63;

pub fn parseBool(text: []const u8) ValueError!bool {
    if (std.mem.eql(u8, text, "1")) return true;
    if (std.mem.eql(u8, text, "0")) return false;
    if (std.mem.eql(u8, text, "t")) return true;
    if (std.mem.eql(u8, text, "f")) return false;
    if (std.mem.eql(u8, text, "T")) return true;
    if (std.mem.eql(u8, text, "F")) return false;
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    if (std.mem.eql(u8, text, "TRUE")) return true;
    if (std.mem.eql(u8, text, "FALSE")) return false;
    if (std.mem.eql(u8, text, "True")) return true;
    if (std.mem.eql(u8, text, "False")) return false;
    return error.InvalidValue;
}

test "parse and format bool" {
    try std.testing.expect(try parseBool("1"));
    try std.testing.expect(try parseBool("T"));
    try std.testing.expect(try parseBool("True"));
    try std.testing.expect(try parseBool("true"));
    try std.testing.expect(!try parseBool("0"));
    try std.testing.expect(!try parseBool("FALSE"));
    try std.testing.expect(!try parseBool("false"));
    try std.testing.expectError(error.InvalidValue, parseBool("yes"));
    try std.testing.expectError(error.InvalidValue, parseBool("TRUE "));
}

pub fn parseInt(text: []const u8) ValueError!i64 {
    if (text.len == 0) return error.InvalidValue;

    var s = text;
    var negative = false;
    if (s[0] == '+') {
        s = s[1..];
    } else if (s[0] == '-') {
        s = s[1..];
        negative = true;
    }

    const magnitude = try parseUintBaseZero(s);
    if (!negative) {
        if (magnitude >= duration_limit) return error.OutOfRange;
        return @intCast(magnitude);
    }
    if (magnitude > duration_limit) return error.OutOfRange;
    if (magnitude == duration_limit) return std.math.minInt(i64);
    return -@as(i64, @intCast(magnitude));
}

pub fn parseUint(text: []const u8) ValueError!u64 {
    return parseUintBaseZero(text);
}

test "parse integer base zero and range" {
    const cases = [_]struct { text: []const u8, expected: i64 }{
        .{ .text = "0", .expected = 0 },
        .{ .text = "010", .expected = 8 },
        .{ .text = "0_10", .expected = 8 },
        .{ .text = "0b10", .expected = 2 },
        .{ .text = "0B_1_0", .expected = 2 },
        .{ .text = "0b1_0", .expected = 2 },
        .{ .text = "0o10", .expected = 8 },
        .{ .text = "0o7_0", .expected = 56 },
        .{ .text = "0x10", .expected = 16 },
        .{ .text = "0x_1", .expected = 1 },
        .{ .text = "0x1_0", .expected = 16 },
        .{ .text = "-0x10", .expected = -16 },
        .{ .text = "+010", .expected = 8 },
        .{ .text = "1_000", .expected = 1000 },
        .{ .text = "9223372036854775807", .expected = std.math.maxInt(i64) },
        .{ .text = "-9223372036854775808", .expected = std.math.minInt(i64) },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try parseInt(case.text));
    }

    const invalid = [_][]const u8{ "", "+", "-", "08", "0x", "0b", "_1", "1_", "1__0", "0_" };
    for (invalid) |text| {
        try std.testing.expectError(error.InvalidValue, parseInt(text));
    }
    try std.testing.expectError(error.OutOfRange, parseInt("9223372036854775808"));
    try std.testing.expectError(error.OutOfRange, parseInt("-9223372036854775809"));
    try std.testing.expectError(error.InvalidValue, parseUint("+10"));
    try std.testing.expectError(error.InvalidValue, parseUint("-10"));
    try std.testing.expectError(error.OutOfRange, parseUint("18446744073709551616"));
    try std.testing.expectEqual(@as(u64, 2), try parseUint("0b1_0"));
    try std.testing.expectEqual(@as(u64, 56), try parseUint("0o7_0"));
    try std.testing.expectEqual(@as(u64, 16), try parseUint("0x1_0"));
}

/// Parses unsigned text using Go's base-0 prefixes and underscore rules.
fn parseUintBaseZero(original: []const u8) ValueError!u64 {
    if (original.len == 0) return error.InvalidValue;

    var s = original;
    var base: u64 = 10;
    if (s[0] == '0') {
        if (s.len >= 3) {
            switch (std.ascii.toLower(s[1])) {
                'b' => {
                    base = 2;
                    s = s[2..];
                },
                'o' => {
                    base = 8;
                    s = s[2..];
                },
                'x' => {
                    base = 16;
                    s = s[2..];
                },
                else => {
                    base = 8;
                    s = s[1..];
                },
            }
        } else {
            base = 8;
            s = s[1..];
        }
    }

    const cutoff = std.math.maxInt(u64) / base + 1;
    var result: u64 = 0;
    var saw_underscore = false;

    for (s) |c| {
        if (c == '_') {
            saw_underscore = true;
            continue;
        }
        const lower = std.ascii.toLower(c);
        const digit: u8 = if (c >= '0' and c <= '9')
            c - '0'
        else if (lower >= 'a' and lower <= 'z')
            lower - 'a' + 10
        else
            return error.InvalidValue;
        if (digit >= base) return error.InvalidValue;

        if (result >= cutoff) return error.OutOfRange;
        result *= base;
        if (digit > std.math.maxInt(u64) - result) return error.OutOfRange;
        result += digit;
    }

    if (saw_underscore and !underscoreOK(original)) return error.InvalidValue;
    return result;
}

/// Mirrors Go's internal `underscoreOK`: an underscore must separate digits
/// (or follow a base prefix) in a syntactically complete numeric literal.
fn underscoreOK(text: []const u8) bool {
    var s = text;
    if (s.len >= 1 and (s[0] == '-' or s[0] == '+')) s = s[1..];

    var i: usize = 0;
    var saw: u8 = '^';
    var hex = false;
    if (s.len >= 2 and s[0] == '0') {
        switch (std.ascii.toLower(s[1])) {
            'b', 'o', 'x' => {
                i = 2;
                saw = '0';
                hex = std.ascii.toLower(s[1]) == 'x';
            },
            else => {},
        }
    }

    while (i < s.len) : (i += 1) {
        const c = s[i];
        const lower = std.ascii.toLower(c);
        if ((c >= '0' and c <= '9') or (hex and lower >= 'a' and lower <= 'f')) {
            saw = '0';
            continue;
        }
        if (c == '_') {
            if (saw != '0') return false;
            saw = '_';
            continue;
        }
        if (saw == '_') return false;
        saw = '!';
    }
    return saw != '_';
}

/// Parse a Go- or Zig-style float literal.
/// Go accepts signed `inf`/`infinity`, unsigned `nan`, decimal and hexadecimal
/// floats (hex requires a `p` exponent), and underscore separators. Zig syntax
/// additionally accepts signed `nan` and hexadecimal floats without a `p`
/// exponent.
pub fn parseFloat(allocator: Allocator, text: []const u8) ValueError!f64 {
    if (text.len == 0) return error.InvalidValue;

    if (parseNan(text)) return std.math.nan(f64);
    if (parseInf(text)) |value| return value;

    var i: usize = 0;
    if (text[i] == '+' or text[i] == '-') {
        i += 1;
        if (i == text.len) return error.InvalidValue;
    }

    const sign_start = i;
    _ = sign_start;
    var hex = false;
    var exp_char: u8 = 'e';
    if (i + 2 < text.len and text[i] == '0' and std.ascii.toLower(text[i + 1]) == 'x') {
        hex = true;
        exp_char = 'p';
        i += 2;
    }

    var saw_digits = false;
    var saw_dot = false;
    var saw_underscore = false;

    while (i < text.len) {
        const c = text[i];
        if (c == '_') {
            saw_underscore = true;
            i += 1;
            continue;
        }
        if (c == '.') {
            if (saw_dot) break;
            saw_dot = true;
            i += 1;
            continue;
        }
        if (c >= '0' and c <= '9') {
            saw_digits = true;
            i += 1;
            continue;
        }
        if (hex) {
            const lower = std.ascii.toLower(c);
            if (lower >= 'a' and lower <= 'f') {
                saw_digits = true;
                i += 1;
                continue;
            }
        }
        break;
    }

    if (!saw_digits) return error.InvalidValue;

    if (i < text.len and std.ascii.toLower(text[i]) == exp_char) {
        i += 1;
        if (i >= text.len) return error.InvalidValue;
        if (text[i] == '+' or text[i] == '-') i += 1;
        if (i >= text.len or text[i] < '0' or text[i] > '9') return error.InvalidValue;
        i += 1;
        while (i < text.len and ((text[i] >= '0' and text[i] <= '9') or text[i] == '_')) {
            if (text[i] == '_') saw_underscore = true;
            i += 1;
        }
    }

    if (i != text.len) return error.InvalidValue;
    if (saw_underscore and !underscoreOK(text)) return error.InvalidValue;

    var cleaned: ?[]u8 = null;
    defer if (cleaned) |bytes| allocator.free(bytes);
    var input = text;
    if (saw_underscore) {
        const bytes = allocator.dupe(u8, text) catch return error.OutOfMemory;
        cleaned = bytes;
        var write_index: usize = 0;
        for (bytes) |c| {
            if (c == '_') continue;
            bytes[write_index] = c;
            write_index += 1;
        }
        input = bytes[0..write_index];
    }

    const value = std.fmt.parseFloat(f64, input) catch return error.InvalidValue;
    if (std.math.isInf(value)) return error.OutOfRange;
    return value;
}

/// Returns a signed infinity for `inf`/`infinity`, or null for other text.
fn parseInf(text: []const u8) ?f64 {
    var s = text;
    var negative = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        negative = s[0] == '-';
        s = s[1..];
    }
    if (!std.ascii.eqlIgnoreCase(s, "inf") and !std.ascii.eqlIgnoreCase(s, "infinity")) {
        return null;
    }
    const inf = std.math.inf(f64);
    return if (negative) -inf else inf;
}

/// Returns whether text is `nan` with an optional sign (a Zig extension).
fn parseNan(text: []const u8) bool {
    var s = text;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) s = s[1..];
    return std.ascii.eqlIgnoreCase(s, "nan");
}

test "parse float syntax and special values" {
    const allocator = std.testing.allocator;
    try std.testing.expect(std.math.isNan(try parseFloat(allocator, "NaN")));
    try std.testing.expect(std.math.isNan(try parseFloat(allocator, "+nan")));
    try std.testing.expect(std.math.isNan(try parseFloat(allocator, "-NaN")));
    try std.testing.expectEqual(std.math.inf(f64), try parseFloat(allocator, "inf"));
    try std.testing.expectEqual(std.math.inf(f64), try parseFloat(allocator, "+INFINITY"));
    try std.testing.expectEqual(-std.math.inf(f64), try parseFloat(allocator, "-Inf"));
    try std.testing.expectEqual(@as(f64, 3.0), try parseFloat(allocator, "0x1.8p1"));
    try std.testing.expectEqual(@as(f64, 0.25), try parseFloat(allocator, "0X1P-2"));
    try std.testing.expectEqual(@as(f64, 1.5), try parseFloat(allocator, "0x1.8"));
    try std.testing.expectEqual(@as(f64, 0.5), try parseFloat(allocator, "0x.8"));
    try std.testing.expectEqual(@as(f64, 16.0), try parseFloat(allocator, "0x1_0"));
    try std.testing.expectEqual(@as(f64, 10.01), try parseFloat(allocator, "1_0.0_1"));
    try std.testing.expectEqual(@as(f64, 1e10), try parseFloat(allocator, "1e1_0"));

    const invalid = [_][]const u8{
        "infin", "0x",   "0x1p",   "1e", "1e+", "1_.0", "1._0",
        "_1.0",  "1.0_", "0x1_p0",
    };
    for (invalid) |text| {
        try std.testing.expectError(error.InvalidValue, parseFloat(allocator, text));
    }
    try std.testing.expectError(error.OutOfRange, parseFloat(allocator, "1e400"));
    try std.testing.expectError(error.OutOfRange, parseFloat(allocator, "-1e400"));
    try std.testing.expectEqual(@as(f64, 0), try parseFloat(allocator, "1e-400"));
}

/// Write Go's `strconv.FormatFloat(value, 'g', -1, 64)` representation.
pub fn writeFloat(writer: *std.Io.Writer, value: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(value)) return writer.writeAll("NaN");
    if (std.math.isInf(value)) {
        return writer.writeAll(if (value < 0) "-Inf" else "+Inf");
    }

    var sci_buffer: [128]u8 = undefined;
    const scientific = std.fmt.float.render(
        &sci_buffer,
        value,
        .{ .mode = .scientific, .precision = null },
    ) catch unreachable;

    var sign_len: usize = 0;
    if (scientific.len > 0 and scientific[0] == '-') sign_len = 1;

    const e_index = std.mem.indexOfScalar(u8, scientific, 'e') orelse unreachable;
    const mantissa = scientific[sign_len..e_index];
    const exponent = std.fmt.parseInt(i32, scientific[e_index + 1 ..], 10) catch unreachable;

    var digits_buffer: [64]u8 = undefined;
    var digit_count: usize = 0;
    for (mantissa) |c| {
        if (c == '.') continue;
        assert(digit_count < digits_buffer.len);
        digits_buffer[digit_count] = c;
        digit_count += 1;
    }
    assert(digit_count > 0);
    const digits = digits_buffer[0..digit_count];

    var output_buffer: [128]u8 = undefined;
    var out: usize = 0;

    if (sign_len == 1) {
        output_buffer[out] = '-';
        out += 1;
    }

    if (exponent < -4 or exponent >= 6) {
        output_buffer[out] = digits[0];
        out += 1;
        if (digits.len > 1) {
            output_buffer[out] = '.';
            out += 1;
            @memcpy(output_buffer[out..][0 .. digits.len - 1], digits[1..]);
            out += digits.len - 1;
        }
        output_buffer[out] = 'e';
        out += 1;
        output_buffer[out] = if (exponent < 0) '-' else '+';
        out += 1;

        const magnitude: u32 = @intCast(if (exponent < 0) -exponent else exponent);
        if (magnitude < 10) {
            output_buffer[out] = '0';
            out += 1;
            output_buffer[out] = '0' + @as(u8, @intCast(magnitude));
            out += 1;
        } else if (magnitude < 100) {
            output_buffer[out] = '0' + @as(u8, @intCast(magnitude / 10));
            output_buffer[out + 1] = '0' + @as(u8, @intCast(magnitude % 10));
            out += 2;
        } else {
            output_buffer[out] = '0' + @as(u8, @intCast(magnitude / 100));
            output_buffer[out + 1] = '0' + @as(u8, @intCast((magnitude / 10) % 10));
            output_buffer[out + 2] = '0' + @as(u8, @intCast(magnitude % 10));
            out += 3;
        }
    } else {
        const decimal_point: i32 = exponent + 1;
        if (decimal_point <= 0) {
            output_buffer[out] = '0';
            output_buffer[out + 1] = '.';
            out += 2;
            var zero_count: usize = @intCast(-decimal_point);
            while (zero_count > 0) : (zero_count -= 1) {
                output_buffer[out] = '0';
                out += 1;
            }
            @memcpy(output_buffer[out..][0..digits.len], digits);
            out += digits.len;
        } else if (decimal_point >= @as(i32, @intCast(digits.len))) {
            @memcpy(output_buffer[out..][0..digits.len], digits);
            out += digits.len;
            var zero_count: usize = @intCast(decimal_point - @as(i32, @intCast(digits.len)));
            while (zero_count > 0) : (zero_count -= 1) {
                output_buffer[out] = '0';
                out += 1;
            }
        } else {
            const split: usize = @intCast(decimal_point);
            @memcpy(output_buffer[out..][0..split], digits[0..split]);
            out += split;
            output_buffer[out] = '.';
            out += 1;
            @memcpy(output_buffer[out..][0 .. digits.len - split], digits[split..]);
            out += digits.len - split;
        }
    }

    try writer.writeAll(output_buffer[0..out]);
}

test "format float follows Go shortest g" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { value: f64, expected: []const u8 }{
        .{ .value = 0, .expected = "0" },
        .{ .value = -0.0, .expected = "-0" },
        .{ .value = 1, .expected = "1" },
        .{ .value = 1.234, .expected = "1.234" },
        .{ .value = 0.0001, .expected = "0.0001" },
        .{ .value = 0.00001, .expected = "1e-05" },
        .{ .value = 100000, .expected = "100000" },
        .{ .value = 1000000, .expected = "1e+06" },
        .{ .value = 1e20, .expected = "1e+20" },
        .{ .value = 1e-20, .expected = "1e-20" },
        .{ .value = 123456789, .expected = "1.23456789e+08" },
        .{ .value = std.math.inf(f64), .expected = "+Inf" },
        .{ .value = -std.math.inf(f64), .expected = "-Inf" },
        .{ .value = std.math.nan(f64), .expected = "NaN" },
        .{ .value = std.math.floatMax(f64), .expected = "1.7976931348623157e+308" },
        .{ .value = std.math.floatMin(f64), .expected = "2.2250738585072014e-308" },
    };
    for (cases) |case| {
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        try writeFloat(&aw.writer, case.value);
        try std.testing.expectEqualStrings(case.expected, aw.written());
    }
}

/// Parse a Go duration such as `1h2m3.5s` into nanoseconds.
pub fn parseDuration(text: []const u8) ValueError!i64 {
    var s = text;
    var negative = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        negative = s[0] == '-';
        s = s[1..];
    }

    if (std.mem.eql(u8, s, "0")) return 0;
    if (s.len == 0) return error.InvalidValue;

    var total: u64 = 0;
    while (s.len > 0) {
        if (!(s[0] == '.' or (s[0] >= '0' and s[0] <= '9'))) {
            return error.InvalidValue;
        }

        const integer_start_len = s.len;
        var value: u64 = 0;
        s = try leadingInt(s, &value);
        const had_integer_digits = integer_start_len != s.len;

        var fraction: u64 = 0;
        var scale: f64 = 1;
        var had_fraction_digits = false;
        if (s.len > 0 and s[0] == '.') {
            s = s[1..];
            const fraction_start_len = s.len;
            s = leadingFraction(s, &fraction, &scale);
            had_fraction_digits = fraction_start_len != s.len;
        }
        if (!had_integer_digits and !had_fraction_digits) return error.InvalidValue;

        var unit_end: usize = 0;
        while (unit_end < s.len) : (unit_end += 1) {
            const c = s[unit_end];
            if (c == '.' or (c >= '0' and c <= '9')) break;
        }
        if (unit_end == 0) return error.InvalidValue;
        const unit = durationUnit(s[0..unit_end]) orelse return error.InvalidValue;
        s = s[unit_end..];

        if (value > duration_limit / unit) return error.InvalidValue;
        value *= unit;

        if (fraction > 0) {
            const fraction_float: f64 = @floatFromInt(fraction);
            const unit_float: f64 = @floatFromInt(unit);
            const increment_float = fraction_float * (unit_float / scale);
            const increment: u64 = @intFromFloat(increment_float);
            value += increment;
            if (value > duration_limit) return error.InvalidValue;
        }

        // Go accumulates in a uint64 and relies on the check below; wrapping
        // here preserves the exact overflow behavior of Go's ParseDuration.
        total +%= value;
        if (total > duration_limit) return error.InvalidValue;
    }

    if (negative) {
        if (total > duration_limit) return error.InvalidValue;
        if (total == duration_limit) return std.math.minInt(i64);
        return -@as(i64, @intCast(total));
    }
    if (total >= duration_limit) return error.InvalidValue;
    return @intCast(total);
}

fn leadingInt(s: []const u8, value: *u64) ValueError![]const u8 {
    var i: usize = 0;
    var result: u64 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < '0' or c > '9') break;
        if (result > duration_limit / 10) return error.InvalidValue;
        result = result * 10 + (c - '0');
        if (result > duration_limit) return error.InvalidValue;
    }
    value.* = result;
    return s[i..];
}

fn leadingFraction(original: []const u8, value: *u64, scale: *f64) []const u8 {
    var i: usize = 0;
    var result: u64 = 0;
    var current_scale: f64 = 1;
    var overflow = false;
    while (i < original.len) : (i += 1) {
        const c = original[i];
        if (c < '0' or c > '9') break;
        if (overflow) continue;
        if (result > (max_i64 - 1) / 10) {
            overflow = true;
            continue;
        }
        const next = result * 10 + (c - '0');
        if (next > max_i64) {
            overflow = true;
            continue;
        }
        result = next;
        current_scale *= 10;
    }
    value.* = result;
    scale.* = current_scale;
    return original[i..];
}

fn durationUnit(unit: []const u8) ?u64 {
    if (std.mem.eql(u8, unit, "ns")) return 1;
    if (std.mem.eql(u8, unit, "us")) return 1000;
    if (std.mem.eql(u8, unit, "\xC2\xB5s")) return 1000;
    if (std.mem.eql(u8, unit, "\xCE\xBCs")) return 1000;
    if (std.mem.eql(u8, unit, "ms")) return 1_000_000;
    if (std.mem.eql(u8, unit, "s")) return 1_000_000_000;
    if (std.mem.eql(u8, unit, "m")) return 60 * 1_000_000_000;
    if (std.mem.eql(u8, unit, "h")) return 3600 * 1_000_000_000;
    return null;
}

/// Write Go's `time.Duration.String()` representation.
pub fn writeDuration(writer: *std.Io.Writer, duration: i64) std.Io.Writer.Error!void {
    var buffer: [32]u8 = undefined;
    var w: usize = buffer.len;

    const negative = duration < 0;
    const raw: u64 = @bitCast(duration);
    var u: u64 = if (negative) 0 -% raw else raw;

    if (u < 1_000_000_000) {
        if (u == 0) return writer.writeAll("0s");

        w -= 1;
        buffer[w] = 's';
        w -= 1;

        var precision: usize = 0;
        if (u < 1_000) {
            precision = 0;
            buffer[w] = 'n';
        } else if (u < 1_000_000) {
            precision = 3;
            w -= 1;
            buffer[w] = 0xC2;
            buffer[w + 1] = 0xB5;
        } else {
            precision = 6;
            buffer[w] = 'm';
        }
        formatFraction(&buffer, &w, &u, precision);
        formatInteger(&buffer, &w, u);
    } else {
        w -= 1;
        buffer[w] = 's';
        formatFraction(&buffer, &w, &u, 9);
        formatInteger(&buffer, &w, u % 60);
        u /= 60;

        if (u > 0) {
            w -= 1;
            buffer[w] = 'm';
            formatInteger(&buffer, &w, u % 60);
            u /= 60;
            if (u > 0) {
                w -= 1;
                buffer[w] = 'h';
                formatInteger(&buffer, &w, u);
            }
        }
    }

    if (negative) {
        w -= 1;
        buffer[w] = '-';
    }
    try writer.writeAll(buffer[w..]);
}

test "parse and format duration" {
    const cases = [_]struct { text: []const u8, expected: i64, formatted: []const u8 }{
        .{ .text = "0", .expected = 0, .formatted = "0s" },
        .{ .text = "1ns", .expected = 1, .formatted = "1ns" },
        .{ .text = "1000ns", .expected = 1000, .formatted = "1\xC2\xB5s" },
        .{ .text = "1500ns", .expected = 1500, .formatted = "1.5\xC2\xB5s" },
        .{ .text = "1us", .expected = 1000, .formatted = "1\xC2\xB5s" },
        .{ .text = "1\xCE\xBCs", .expected = 1000, .formatted = "1\xC2\xB5s" },
        .{ .text = "1.5ms", .expected = 1_500_000, .formatted = "1.5ms" },
        .{ .text = "1s", .expected = 1_000_000_000, .formatted = "1s" },
        .{ .text = "1m", .expected = 60_000_000_000, .formatted = "1m0s" },
        .{ .text = "1h", .expected = 3_600_000_000_000, .formatted = "1h0m0s" },
        .{ .text = "1h2m3.004005006s", .expected = 3_723_004_005_006, .formatted = "1h2m3.004005006s" },
        .{ .text = "-1.5s", .expected = -1_500_000_000, .formatted = "-1.5s" },
        .{ .text = ".5s", .expected = 500_000_000, .formatted = "500ms" },
        .{ .text = "1.s", .expected = 1_000_000_000, .formatted = "1s" },
        .{ .text = "9223372036854775807ns", .expected = std.math.maxInt(i64), .formatted = "2562047h47m16.854775807s" },
        .{ .text = "-9223372036854775808ns", .expected = std.math.minInt(i64), .formatted = "-2562047h47m16.854775808s" },
    };
    for (cases) |case| {
        const parsed = try parseDuration(case.text);
        try std.testing.expectEqual(case.expected, parsed);
        var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer aw.deinit();
        try writeDuration(&aw.writer, parsed);
        try std.testing.expectEqualStrings(case.formatted, aw.written());
    }

    const invalid = [_][]const u8{ "", "+", "-", ".s", "1e3s", "1d", "1", "999999999999999999999999ns" };
    for (invalid) |text| {
        try std.testing.expectError(error.InvalidValue, parseDuration(text));
    }
}

fn formatFraction(buffer: []u8, w: *usize, value: *u64, precision: usize) void {
    var should_print = false;
    var i: usize = 0;
    while (i < precision) : (i += 1) {
        const digit = value.* % 10;
        should_print = should_print or digit != 0;
        if (should_print) {
            w.* -= 1;
            buffer[w.*] = '0' + @as(u8, @intCast(digit));
        }
        value.* /= 10;
    }
    if (should_print) {
        w.* -= 1;
        buffer[w.*] = '.';
    }
}

fn formatInteger(buffer: []u8, w: *usize, initial_value: u64) void {
    var value = initial_value;
    if (value == 0) {
        w.* -= 1;
        buffer[w.*] = '0';
        return;
    }
    while (value > 0) {
        w.* -= 1;
        buffer[w.*] = '0' + @as(u8, @intCast(value % 10));
        value /= 10;
    }
}
