//! A Zig port of Go's `flag` package with explicit ownership and typed errors.

const std = @import("std");
const parse = @import("parse.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    InvalidName,
    DuplicateName,
    UnknownFlag,
    MissingValue,
    BadSyntax,
    InvalidValue,
    OutOfRange,
    HelpRequested,
    WriteFailed,
};

pub const Value = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        set: *const fn (ptr: *anyopaque, text: []const u8) anyerror!void,
        string: *const fn (ptr: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void,
        is_bool_flag: *const fn (ptr: *anyopaque) bool = defaultIsBoolFlag,
        is_zero_default: *const fn (ptr: *anyopaque, def_value: []const u8) bool = defaultIsZeroDefault,
    };

    fn defaultIsBoolFlag(_: *anyopaque) bool {
        return false;
    }

    fn defaultIsZeroDefault(_: *anyopaque, def_value: []const u8) bool {
        return def_value.len == 0;
    }

    pub fn set(self: Value, text: []const u8) anyerror!void {
        return self.vtable.set(self.ptr, text);
    }

    pub fn write(self: Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.vtable.string(self.ptr, writer);
    }

    pub fn isBoolFlag(self: Value) bool {
        return self.vtable.is_bool_flag(self.ptr);
    }

    pub fn isZeroDefault(self: Value, def_value: []const u8) bool {
        return self.vtable.is_zero_default(self.ptr, def_value);
    }
};

pub const Flag = struct {
    name: []const u8,
    usage: []const u8,
    value: Value,
    def_value: []const u8,
    type_name: []const u8,
    is_string: bool = false,
    is_zero_default: bool = false,
    actual: bool = false,
    cleanup: ?Cleanup = null,
};

/// Type-erased destructor for storage owned by a `Value` context.
/// `FlagSet.deinit` invokes it before releasing the `Flag` metadata.
const Cleanup = struct {
    ctx: *anyopaque,
    destroy: *const fn (ctx: *anyopaque, allocator: Allocator) void,
};

const BuiltinKind = enum {
    boolean,
    int,
    uint,
    float,
    duration,
};

/// Returns the runtime adapter type for one built-in value type and kind.
/// The adapter parses and formats through `Value.VTable`, and records whether
/// `target` is owned by the set so `destroyAny` can release it.
fn BuiltinValue(comptime T: type, comptime kind: BuiltinKind) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        target: *T,
        owns_target: bool,

        const vtable: Value.VTable = .{
            .set = set,
            .string = string,
            .is_bool_flag = isBoolFlag,
        };

        fn set(ptr: *anyopaque, text: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            switch (kind) {
                .boolean => self.target.* = try parse.parseBool(text),
                .int => self.target.* = try parse.parseInt(text),
                .uint => self.target.* = try parse.parseUint(text),
                .float => self.target.* = try parse.parseFloat(self.allocator, text),
                .duration => self.target.* = try parse.parseDuration(text),
            }
        }

        fn string(ptr: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            switch (kind) {
                .boolean => try writer.writeAll(if (self.target.*) "true" else "false"),
                .int => try writer.print("{d}", .{self.target.*}),
                .uint => try writer.print("{d}", .{self.target.*}),
                .duration => try parse.writeDuration(writer, self.target.*),
                .float => try parse.writeFloat(writer, self.target.*),
            }
        }

        fn isBoolFlag(_: *anyopaque) bool {
            return kind == .boolean;
        }

        fn value(self: *Self) Value {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn destroyAny(ptr: *anyopaque, allocator: Allocator) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            if (self.owns_target) allocator.destroy(self.target);
            allocator.destroy(self);
        }
    };
}

/// Owned string adapter: `set` stores a copy and frees the previous value.
const StringValue = struct {
    allocator: Allocator,
    target: *[]const u8,
    owns_target: bool,
    owned_value: []u8,

    const vtable: Value.VTable = .{
        .set = set,
        .string = string,
    };

    fn set(ptr: *anyopaque, text: []const u8) anyerror!void {
        const self: *StringValue = @ptrCast(@alignCast(ptr));
        const copy = self.allocator.dupe(u8, text) catch return error.OutOfMemory;
        self.allocator.free(self.owned_value);
        self.owned_value = copy;
        self.target.* = copy;
    }

    fn string(ptr: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *StringValue = @ptrCast(@alignCast(ptr));
        try writer.writeAll(self.target.*);
    }

    fn value(self: *StringValue) Value {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn destroyAny(ptr: *anyopaque, allocator: Allocator) void {
        const self: *StringValue = @ptrCast(@alignCast(ptr));
        allocator.free(self.owned_value);
        if (self.owns_target) allocator.destroy(self.target);
        allocator.destroy(self);
    }
};

pub const FlagSet = struct {
    allocator: Allocator,
    name: []const u8,
    flags: std.StringHashMap(*Flag),
    remaining_args: []const []const u8 = &.{},
    output: ?*std.Io.Writer = null,
    usage_fn: ?*const fn (*FlagSet) Error!void = null,
    message_text: ?[]u8 = null,

    pub fn init(allocator: Allocator, name: []const u8) Error!FlagSet {
        const owned_name = allocator.dupe(u8, name) catch return error.OutOfMemory;
        return .{
            .allocator = allocator,
            .name = owned_name,
            .flags = std.StringHashMap(*Flag).init(allocator),
        };
    }

    pub fn deinit(self: *FlagSet) void {
        var it = self.flags.iterator();
        while (it.next()) |entry| {
            const flag = entry.value_ptr.*;
            if (flag.cleanup) |cleanup| cleanup.destroy(cleanup.ctx, self.allocator);
            self.allocator.free(flag.name);
            self.allocator.free(flag.usage);
            self.allocator.free(flag.def_value);
            self.allocator.destroy(flag);
        }
        self.flags.deinit();
        if (self.message_text) |text| self.allocator.free(text);
        self.allocator.free(self.name);
        self.* = undefined;
    }

    pub fn setOutput(self: *FlagSet, writer: ?*std.Io.Writer) void {
        self.output = writer;
    }

    pub fn setUsage(self: *FlagSet, usage_fn: *const fn (*FlagSet) Error!void) void {
        self.usage_fn = usage_fn;
    }

    pub fn lookup(self: *FlagSet, name: []const u8) ?*Flag {
        return self.flags.get(name);
    }

    pub fn visited(self: *FlagSet, name: []const u8) bool {
        const flag = self.flags.get(name) orelse return false;
        return flag.actual;
    }

    pub fn visitedCount(self: *FlagSet) usize {
        var count: usize = 0;
        var it = self.flags.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.actual) count += 1;
        }
        return count;
    }

    pub fn args(self: *const FlagSet) []const []const u8 {
        return self.remaining_args;
    }

    pub fn message(self: *const FlagSet) ?[]const u8 {
        return self.message_text;
    }

    pub fn set(self: *FlagSet, name: []const u8, text: []const u8) Error!void {
        const flag = self.flags.get(name) orelse return error.UnknownFlag;
        flag.value.set(text) catch |err| return classifyValueError(err);
        flag.actual = true;
    }

    pub fn parse(self: *FlagSet, arguments: []const []const u8) Error!void {
        if (self.message_text) |old_message| {
            self.allocator.free(old_message);
            self.message_text = null;
        }
        self.remaining_args = arguments;

        var i: usize = 0;
        while (i < arguments.len) {
            const argument = arguments[i];
            if (argument.len < 2 or argument[0] != '-') {
                self.remaining_args = arguments[i..];
                return;
            }

            var minuses: usize = 1;
            if (argument[1] == '-') {
                minuses = 2;
                if (argument.len == 2) {
                    i += 1;
                    self.remaining_args = arguments[i..];
                    return;
                }
            }

            const name_and_value = argument[minuses..];
            if (name_and_value.len == 0 or name_and_value[0] == '-' or name_and_value[0] == '=') {
                return self.failBadSyntax(argument);
            }

            // As in Go's parseOne, consume the flag token before looking it up.
            i += 1;
            self.remaining_args = arguments[i..];

            var name = name_and_value;
            var has_value = false;
            var text: []const u8 = "";
            if (std.mem.indexOfScalar(u8, name_and_value, '=')) |equals_index| {
                name = name_and_value[0..equals_index];
                text = name_and_value[equals_index + 1 ..];
                has_value = true;
            }

            const flag = self.flags.get(name) orelse {
                if (std.mem.eql(u8, name, "h") or std.mem.eql(u8, name, "help")) {
                    return self.handleHelp();
                }
                return self.failUnknown(name);
            };

            if (flag.value.isBoolFlag()) {
                if (has_value) {
                    flag.value.set(text) catch |err| {
                        return self.failInvalid(.boolean, err, text, flag.name);
                    };
                } else {
                    flag.value.set("true") catch |err| {
                        return self.failInvalid(.implicit_boolean, err, "", flag.name);
                    };
                }
            } else {
                if (!has_value) {
                    if (i >= arguments.len) return self.failMissing(flag.name);
                    text = arguments[i];
                    i += 1;
                    self.remaining_args = arguments[i..];
                }
                flag.value.set(text) catch |err| {
                    return self.failInvalid(.value, err, text, flag.name);
                };
            }
            flag.actual = true;
        }
        self.remaining_args = arguments[i..];
    }

    test "direct set updates visited state only on success" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        const count = try flag_set.addInt("count", 1, "count");

        try std.testing.expectError(error.UnknownFlag, flag_set.set("missing", "5"));
        try std.testing.expect(!flag_set.visited("count"));
        try std.testing.expectEqual(@as(usize, 0), flag_set.visitedCount());

        try flag_set.set("count", "5");
        try std.testing.expectEqual(@as(i64, 5), count.*);
        try std.testing.expect(flag_set.visited("count"));
        try std.testing.expectEqual(@as(usize, 1), flag_set.visitedCount());

        try std.testing.expectError(error.InvalidValue, flag_set.set("count", "bad"));
        try std.testing.expectEqual(@as(i64, 5), count.*);
        try std.testing.expect(flag_set.visited("count"));
        try std.testing.expectEqual(@as(usize, 1), flag_set.visitedCount());

        try std.testing.expectError(error.OutOfRange, flag_set.set("count", "999999999999999999999999"));
        try std.testing.expectEqual(@as(i64, 5), count.*);
        try std.testing.expect(flag_set.visited("count"));
        try std.testing.expect(flag_set.message() == null);
    }

    test "parse sets built-in values and tracks remaining arguments" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        const verbose = try flag_set.addBool("verbose", false, "verbose");
        const count = try flag_set.addInt("count", 1, "count");
        const unsigned = try flag_set.addUint("unsigned", 0, "unsigned");
        const ratio = try flag_set.addFloat("ratio", 1.0, "ratio");
        const delay = try flag_set.addDuration("delay", 0, "delay");
        const name = try flag_set.addString("name", "world", "name");

        try std.testing.expectEqual(@as(usize, 0), flag_set.args().len);
        try std.testing.expectEqual(@as(usize, 0), flag_set.visitedCount());

        const arguments = [_][]const u8{
            "--verbose",
            "-count",
            "-42",
            "-unsigned=0xff",
            "-ratio",
            "1.5e2",
            "-name=zig=lang",
            "-delay",
            "1m30s",
            "tail",
            "-ignored",
        };
        try flag_set.parse(&arguments);

        try std.testing.expect(verbose.*);
        try std.testing.expectEqual(@as(i64, -42), count.*);
        try std.testing.expectEqual(@as(u64, 255), unsigned.*);
        try std.testing.expectEqual(@as(f64, 150.0), ratio.*);
        try std.testing.expectEqual(@as(i64, 90_000_000_000), delay.*);
        try std.testing.expectEqualStrings("zig=lang", name.*);

        const remaining = flag_set.args();
        try std.testing.expectEqual(@as(usize, 2), remaining.len);
        try std.testing.expectEqualStrings("tail", remaining[0]);
        try std.testing.expectEqualStrings("-ignored", remaining[1]);

        try std.testing.expect(flag_set.visited("verbose"));
        try std.testing.expect(flag_set.visited("count"));
        try std.testing.expect(flag_set.visited("unsigned"));
        try std.testing.expect(flag_set.visited("ratio"));
        try std.testing.expect(flag_set.visited("delay"));
        try std.testing.expect(flag_set.visited("name"));
        try std.testing.expect(!flag_set.visited("missing"));
        try std.testing.expectEqual(@as(usize, 6), flag_set.visitedCount());
        try std.testing.expect(flag_set.lookup("count").?.actual);

        const second = [_][]const u8{ "-count=7", "-name", "copy", "-verbose=false" };
        try flag_set.parse(&second);
        try std.testing.expectEqual(@as(i64, 7), count.*);
        try std.testing.expectEqualStrings("copy", name.*);
        try std.testing.expect(!verbose.*);
        try std.testing.expectEqual(@as(usize, 0), flag_set.args().len);
        try std.testing.expectEqual(@as(usize, 6), flag_set.visitedCount());
    }

    test "parse accepts Zig numeric literal forms" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        const count = try flag_set.addInt("count", 0, "count");
        const unsigned = try flag_set.addUint("unsigned", 0, "unsigned");
        const ratio = try flag_set.addFloat("ratio", 0, "ratio");

        const arguments = [_][]const u8{
            "-count=0x1_0",
            "-unsigned",
            "0o1_7",
            "-ratio",
            "0x1.8",
        };
        try flag_set.parse(&arguments);

        try std.testing.expectEqual(@as(i64, 16), count.*);
        try std.testing.expectEqual(@as(u64, 15), unsigned.*);
        try std.testing.expectEqual(@as(f64, 1.5), ratio.*);
    }

    test "parse handles terminators and flag-looking values" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        const b = try flag_set.addBool("b", false, "bool");
        const i = try flag_set.addInt("i", 0, "int");
        const s = try flag_set.addString("s", "default", "string");

        const with_terminator = [_][]const u8{ "-i", "-7", "-b", "--", "-i", "9" };
        try flag_set.parse(&with_terminator);
        try std.testing.expectEqual(@as(i64, -7), i.*);
        try std.testing.expect(b.*);
        try std.testing.expectEqual(@as(usize, 2), flag_set.args().len);
        try std.testing.expectEqualStrings("-i", flag_set.args()[0]);
        try std.testing.expectEqualStrings("9", flag_set.args()[1]);

        const single_dash = [_][]const u8{"-"};
        try flag_set.parse(&single_dash);
        try std.testing.expectEqual(@as(usize, 1), flag_set.args().len);
        try std.testing.expectEqualStrings("-", flag_set.args()[0]);

        const bare_terminator = [_][]const u8{"--"};
        try flag_set.parse(&bare_terminator);
        try std.testing.expectEqual(@as(usize, 0), flag_set.args().len);

        const flag_like_value = [_][]const u8{ "-s", "--not-a-flag" };
        try flag_set.parse(&flag_like_value);
        try std.testing.expectEqualStrings("--not-a-flag", s.*);
        try std.testing.expectEqual(@as(usize, 0), flag_set.args().len);

        const empty_value = [_][]const u8{"-s="};
        try flag_set.parse(&empty_value);
        try std.testing.expectEqualStrings("", s.*);
        try std.testing.expectEqual(@as(usize, 0), flag_set.args().len);

        const stop_at_positional = [_][]const u8{ "plain", "-b" };
        try flag_set.parse(&stop_at_positional);
        try std.testing.expectEqual(@as(usize, 2), flag_set.args().len);
        try std.testing.expectEqualStrings("plain", flag_set.args()[0]);
        try std.testing.expectEqualStrings("-b", flag_set.args()[1]);
    }

    test "parse failures preserve values and emit Go diagnostics" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        const b = try flag_set.addBool("b", false, "enable b");
        const count = try flag_set.addInt("count", 3, "count `times`");
        const delay = try flag_set.addDuration("delay", 0, "wait");
        const name = try flag_set.addString("name", "world", "name to greet");
        const ratio = try flag_set.addFloat("ratio", 1.5, "ratio");
        const u = try flag_set.addUint("u", 0, "unsigned");

        var output = std.Io.Writer.Allocating.init(allocator);
        defer output.deinit();
        flag_set.setOutput(&output.writer);

        const Case = struct {
            arguments: []const []const u8,
            expected_error: Error,
            expected_message: []const u8,
        };
        const cases = [_]Case{
            .{
                .arguments = &.{"-bogus"},
                .expected_error = error.UnknownFlag,
                .expected_message = "flag provided but not defined: -bogus",
            },
            .{
                .arguments = &.{"-count"},
                .expected_error = error.MissingValue,
                .expected_message = "flag needs an argument: -count",
            },
            .{
                .arguments = &.{"---bad"},
                .expected_error = error.BadSyntax,
                .expected_message = "bad flag syntax: ---bad",
            },
            .{
                .arguments = &.{"-count=abc"},
                .expected_error = error.InvalidValue,
                .expected_message = "invalid value \"abc\" for flag -count: parse error",
            },
            .{
                .arguments = &.{"-ratio=1e400"},
                .expected_error = error.OutOfRange,
                .expected_message = "invalid value \"1e400\" for flag -ratio: value out of range",
            },
            .{
                .arguments = &.{"-b=abc"},
                .expected_error = error.InvalidValue,
                .expected_message = "invalid boolean value \"abc\" for -b: parse error",
            },
            .{
                .arguments = &.{"-count="},
                .expected_error = error.InvalidValue,
                .expected_message = "invalid value \"\" for flag -count: parse error",
            },
        };

        for (cases) |case| {
            output.clearRetainingCapacity();

            try std.testing.expectError(case.expected_error, flag_set.parse(case.arguments));
            try std.testing.expectEqualStrings(case.expected_message, flag_set.message().?);

            var expected_output = std.Io.Writer.Allocating.init(allocator);
            defer expected_output.deinit();
            try expected_output.writer.print("{s}\n{s}", .{ case.expected_message, sample_usage });
            try std.testing.expectEqualStrings(expected_output.written(), output.written());
        }

        try std.testing.expect(!b.*);
        try std.testing.expectEqual(@as(i64, 3), count.*);
        try std.testing.expectEqual(@as(i64, 0), delay.*);
        try std.testing.expectEqualStrings("world", name.*);
        try std.testing.expectEqual(@as(f64, 1.5), ratio.*);
        try std.testing.expectEqual(@as(u64, 0), u.*);
        try std.testing.expectEqual(@as(usize, 0), flag_set.visitedCount());

        output.clearRetainingCapacity();
        const unknown_with_tail = [_][]const u8{ "-bogus", "tail" };
        try std.testing.expectError(error.UnknownFlag, flag_set.parse(&unknown_with_tail));
        try std.testing.expectEqual(@as(usize, 1), flag_set.args().len);
        try std.testing.expectEqualStrings("tail", flag_set.args()[0]);

        output.clearRetainingCapacity();
        const separate_bad_value = [_][]const u8{ "-count", "oops", "tail" };
        try std.testing.expectError(error.InvalidValue, flag_set.parse(&separate_bad_value));
        try std.testing.expectEqual(@as(usize, 1), flag_set.args().len);
        try std.testing.expectEqualStrings("tail", flag_set.args()[0]);

        output.clearRetainingCapacity();
        const bad_syntax_with_tail = [_][]const u8{ "---bad", "tail" };
        try std.testing.expectError(error.BadSyntax, flag_set.parse(&bad_syntax_with_tail));
        try std.testing.expectEqual(@as(usize, 2), flag_set.args().len);
        try std.testing.expectEqualStrings("---bad", flag_set.args()[0]);
        try std.testing.expectEqualStrings("tail", flag_set.args()[1]);
    }

    fn checkNewName(self: *FlagSet, name: []const u8) Error!void {
        if (name.len == 0 or name[0] == '-' or std.mem.indexOfScalar(u8, name, '=') != null) {
            return error.InvalidName;
        }
        if (self.flags.get(name) != null) return error.DuplicateName;
    }

    fn addFlagInternal(
        self: *FlagSet,
        name: []const u8,
        usage: []const u8,
        value: Value,
        def_value: []const u8,
        type_name: []const u8,
        is_zero_default: bool,
        is_string: bool,
        cleanup: ?Cleanup,
    ) Error!*Flag {
        try self.checkNewName(name);

        const owned_name = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned_name);
        const owned_usage = self.allocator.dupe(u8, usage) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned_usage);
        const flag = self.allocator.create(Flag) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(flag);

        flag.* = .{
            .name = owned_name,
            .usage = owned_usage,
            .value = value,
            .def_value = def_value,
            .type_name = type_name,
            .is_string = is_string,
            .is_zero_default = is_zero_default,
            .cleanup = cleanup,
        };
        self.flags.put(owned_name, flag) catch return error.OutOfMemory;
        return flag;
    }

    /// Captures the value's current text as the set-owned default shown by
    /// `printDefaults`.
    fn captureValueString(self: *FlagSet, value: Value) Error![]u8 {
        var allocating = std.Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();
        value.write(&allocating.writer) catch return error.OutOfMemory;
        return allocating.toOwnedSlice() catch return error.OutOfMemory;
    }

    pub fn addVar(self: *FlagSet, name: []const u8, usage: []const u8, value: Value) Error!void {
        try self.checkNewName(name);
        const def_value = try self.captureValueString(value);
        errdefer self.allocator.free(def_value);
        const is_zero_default = value.isZeroDefault(def_value);
        _ = try self.addFlagInternal(name, usage, value, def_value, "", is_zero_default, false, null);
    }

    fn addTyped(
        self: *FlagSet,
        comptime T: type,
        comptime kind: BuiltinKind,
        name: []const u8,
        default_value: T,
        usage: []const u8,
        provided_target: ?*T,
    ) Error!*T {
        try self.checkNewName(name);
        const owns_target = provided_target == null;
        const target: *T = if (provided_target) |existing| existing else blk: {
            const created = self.allocator.create(T) catch return error.OutOfMemory;
            break :blk created;
        };
        target.* = default_value;

        const Context = BuiltinValue(T, kind);
        const context = self.allocator.create(Context) catch {
            if (owns_target) self.allocator.destroy(target);
            return error.OutOfMemory;
        };
        context.* = .{
            .allocator = self.allocator,
            .target = target,
            .owns_target = owns_target,
        };
        errdefer Context.destroyAny(context, self.allocator);

        const value = context.value();
        const def_value = try self.captureValueString(value);
        errdefer self.allocator.free(def_value);

        const type_name: []const u8 = switch (kind) {
            .boolean => "bool",
            .int => "int",
            .uint => "uint",
            .float => "float",
            .duration => "duration",
        };
        const is_zero: bool = switch (kind) {
            .boolean => !default_value,
            .int => default_value == 0,
            .uint => default_value == 0,
            .float => default_value == 0,
            .duration => default_value == 0,
        };
        const cleanup = Cleanup{ .ctx = context, .destroy = Context.destroyAny };
        _ = try self.addFlagInternal(
            name,
            usage,
            value,
            def_value,
            type_name,
            is_zero,
            false,
            cleanup,
        );
        return target;
    }

    fn addStringImpl(
        self: *FlagSet,
        name: []const u8,
        default_value: []const u8,
        usage: []const u8,
        provided_target: ?*[]const u8,
    ) Error!*[]const u8 {
        try self.checkNewName(name);
        const owns_target = provided_target == null;
        const target: *[]const u8 = if (provided_target) |existing| existing else blk: {
            const created = self.allocator.create([]const u8) catch return error.OutOfMemory;
            break :blk created;
        };

        const copy = self.allocator.dupe(u8, default_value) catch {
            if (owns_target) self.allocator.destroy(target);
            return error.OutOfMemory;
        };
        target.* = copy;

        const context = self.allocator.create(StringValue) catch {
            self.allocator.free(copy);
            if (owns_target) self.allocator.destroy(target);
            return error.OutOfMemory;
        };
        context.* = .{
            .allocator = self.allocator,
            .target = target,
            .owns_target = owns_target,
            .owned_value = copy,
        };
        errdefer StringValue.destroyAny(context, self.allocator);

        const value = context.value();
        const def_value = try self.captureValueString(value);
        errdefer self.allocator.free(def_value);
        const cleanup = Cleanup{ .ctx = context, .destroy = StringValue.destroyAny };
        _ = try self.addFlagInternal(
            name,
            usage,
            value,
            def_value,
            "string",
            default_value.len == 0,
            true,
            cleanup,
        );
        return target;
    }

    pub fn addBool(self: *FlagSet, name: []const u8, default_value: bool, usage: []const u8) Error!*bool {
        return self.addTyped(bool, .boolean, name, default_value, usage, null);
    }

    pub fn addBoolVar(self: *FlagSet, name: []const u8, default_value: bool, usage: []const u8, target: *bool) Error!void {
        _ = try self.addTyped(bool, .boolean, name, default_value, usage, target);
    }

    pub fn addInt(self: *FlagSet, name: []const u8, default_value: i64, usage: []const u8) Error!*i64 {
        return self.addTyped(i64, .int, name, default_value, usage, null);
    }

    pub fn addIntVar(self: *FlagSet, name: []const u8, default_value: i64, usage: []const u8, target: *i64) Error!void {
        _ = try self.addTyped(i64, .int, name, default_value, usage, target);
    }

    pub fn addUint(self: *FlagSet, name: []const u8, default_value: u64, usage: []const u8) Error!*u64 {
        return self.addTyped(u64, .uint, name, default_value, usage, null);
    }

    pub fn addUintVar(self: *FlagSet, name: []const u8, default_value: u64, usage: []const u8, target: *u64) Error!void {
        _ = try self.addTyped(u64, .uint, name, default_value, usage, target);
    }

    pub fn addFloat(self: *FlagSet, name: []const u8, default_value: f64, usage: []const u8) Error!*f64 {
        return self.addTyped(f64, .float, name, default_value, usage, null);
    }

    pub fn addFloatVar(self: *FlagSet, name: []const u8, default_value: f64, usage: []const u8, target: *f64) Error!void {
        _ = try self.addTyped(f64, .float, name, default_value, usage, target);
    }

    pub fn addDuration(self: *FlagSet, name: []const u8, default_value: i64, usage: []const u8) Error!*i64 {
        return self.addTyped(i64, .duration, name, default_value, usage, null);
    }

    pub fn addDurationVar(self: *FlagSet, name: []const u8, default_value: i64, usage: []const u8, target: *i64) Error!void {
        _ = try self.addTyped(i64, .duration, name, default_value, usage, target);
    }

    pub fn addString(self: *FlagSet, name: []const u8, default_value: []const u8, usage: []const u8) Error!*[]const u8 {
        return self.addStringImpl(name, default_value, usage, null);
    }

    pub fn addStringVar(self: *FlagSet, name: []const u8, default_value: []const u8, usage: []const u8, target: *[]const u8) Error!void {
        _ = try self.addStringImpl(name, default_value, usage, target);
    }

    test "registration exposes metadata and rejects invalid names" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        const bool_value = try flag_set.addBool("b", false, "enable b");
        const int_value = try flag_set.addInt("count", 3, "count `times`");
        const float_value = try flag_set.addFloat("ratio", 1.5, "ratio");
        const duration_value = try flag_set.addDuration("delay", 0, "wait");
        const uint_value = try flag_set.addUint("u", 0, "unsigned");
        const string_value = try flag_set.addString("name", "world", "name to greet");

        try std.testing.expect(!bool_value.*);
        try std.testing.expectEqual(@as(i64, 3), int_value.*);
        try std.testing.expectEqual(@as(f64, 1.5), float_value.*);
        try std.testing.expectEqual(@as(i64, 0), duration_value.*);
        try std.testing.expectEqual(@as(u64, 0), uint_value.*);
        try std.testing.expectEqualStrings("world", string_value.*);

        var bool_var: bool = true;
        try flag_set.addBoolVar("bv", false, "bool var", &bool_var);
        try std.testing.expect(!bool_var);

        var int_var: i64 = 99;
        try flag_set.addIntVar("iv", 7, "int var", &int_var);
        try std.testing.expectEqual(@as(i64, 7), int_var);

        var uint_var: u64 = 99;
        try flag_set.addUintVar("uv", 8, "uint var", &uint_var);
        try std.testing.expectEqual(@as(u64, 8), uint_var);

        var float_var: f64 = 99;
        try flag_set.addFloatVar("fv", 2.5, "float var", &float_var);
        try std.testing.expectEqual(@as(f64, 2.5), float_var);

        var duration_var: i64 = 99;
        try flag_set.addDurationVar("dv", 1_500_000_000, "duration var", &duration_var);
        try std.testing.expectEqual(@as(i64, 1_500_000_000), duration_var);

        var string_var: []const u8 = "old";
        try flag_set.addStringVar("sv", "new", "string var", &string_var);
        try std.testing.expectEqualStrings("new", string_var);

        const count_flag = flag_set.lookup("count").?;
        try std.testing.expectEqualStrings("count", count_flag.name);
        try std.testing.expectEqualStrings("count `times`", count_flag.usage);
        try std.testing.expectEqualStrings("3", count_flag.def_value);
        try std.testing.expectEqualStrings("int", count_flag.type_name);
        try std.testing.expect(!count_flag.is_string);
        try std.testing.expect(!count_flag.is_zero_default);
        try std.testing.expect(!count_flag.actual);

        const b_flag = flag_set.lookup("b").?;
        try std.testing.expectEqualStrings("false", b_flag.def_value);
        try std.testing.expect(b_flag.is_zero_default);

        const delay_flag = flag_set.lookup("delay").?;
        try std.testing.expectEqualStrings("0s", delay_flag.def_value);
        try std.testing.expect(delay_flag.is_zero_default);

        const name_flag = flag_set.lookup("name").?;
        try std.testing.expectEqualStrings("string", name_flag.type_name);
        try std.testing.expect(name_flag.is_string);
        try std.testing.expect(!name_flag.is_zero_default);

        try std.testing.expect(flag_set.lookup("missing") == null);

        var rejected_int: i64 = 42;
        try std.testing.expectError(error.InvalidName, flag_set.addIntVar("", 5, "bad", &rejected_int));
        try std.testing.expectError(error.InvalidName, flag_set.addIntVar("-bad", 5, "bad", &rejected_int));
        try std.testing.expectError(error.InvalidName, flag_set.addIntVar("a=b", 5, "bad", &rejected_int));
        try std.testing.expectEqual(@as(i64, 42), rejected_int);

        var rejected_string: []const u8 = "keep";
        try std.testing.expectError(error.InvalidName, flag_set.addStringVar("", "new", "bad", &rejected_string));
        try std.testing.expectEqualStrings("keep", rejected_string);

        try std.testing.expectError(error.DuplicateName, flag_set.addInt("count", 9, "duplicate"));
        try std.testing.expectEqualStrings("3", flag_set.lookup("count").?.def_value);
        try std.testing.expectEqual(@as(i64, 3), int_value.*);
    }

    fn replaceMessage(self: *FlagSet, owned: []u8) void {
        if (self.message_text) |old_message| self.allocator.free(old_message);
        self.message_text = owned;
    }

    fn setMessageLiteral(self: *FlagSet, text: []const u8) Error!void {
        const owned = self.allocator.dupe(u8, text) catch return error.OutOfMemory;
        self.replaceMessage(owned);
    }

    fn emitErrorAndUsage(self: *FlagSet) Error!void {
        if (self.output) |writer| {
            if (self.message_text) |text| {
                writer.writeAll(text) catch return error.WriteFailed;
                writer.writeByte('\n') catch return error.WriteFailed;
            }
        }
        try self.emitUsage();
    }

    fn emitUsage(self: *FlagSet) Error!void {
        if (self.usage_fn) |usage_fn| return usage_fn(self);
        try self.printUsage();
    }

    const InvalidKind = enum {
        value,
        boolean,
        implicit_boolean,
    };

    fn failInvalid(
        self: *FlagSet,
        kind: InvalidKind,
        err: anyerror,
        text: []const u8,
        name: []const u8,
    ) Error {
        const typed = classifyValueError(err);
        if (typed == error.OutOfMemory) return error.OutOfMemory;

        var allocating = std.Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();
        const writer = &allocating.writer;
        switch (kind) {
            .value => {
                writer.writeAll("invalid value ") catch return error.OutOfMemory;
                writeQuote(writer, text) catch return error.OutOfMemory;
                writer.print(" for flag -{s}: {s}", .{ name, valueErrorText(err) }) catch {
                    return error.OutOfMemory;
                };
            },
            .boolean => {
                writer.writeAll("invalid boolean value ") catch return error.OutOfMemory;
                writeQuote(writer, text) catch return error.OutOfMemory;
                writer.print(" for -{s}: {s}", .{ name, valueErrorText(err) }) catch {
                    return error.OutOfMemory;
                };
            },
            .implicit_boolean => {
                writer.print("invalid boolean flag {s}: {s}", .{ name, valueErrorText(err) }) catch {
                    return error.OutOfMemory;
                };
            },
        }

        const owned = allocating.toOwnedSlice() catch return error.OutOfMemory;
        self.replaceMessage(owned);
        self.emitErrorAndUsage() catch |emit_error| return emit_error;
        return typed;
    }

    fn failUnknown(self: *FlagSet, name: []const u8) Error {
        var allocating = std.Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();
        allocating.writer.print("flag provided but not defined: -{s}", .{name}) catch {
            return error.OutOfMemory;
        };
        const owned = allocating.toOwnedSlice() catch return error.OutOfMemory;
        self.replaceMessage(owned);
        self.emitErrorAndUsage() catch |err| return err;
        return error.UnknownFlag;
    }

    fn failMissing(self: *FlagSet, name: []const u8) Error {
        var allocating = std.Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();
        allocating.writer.print("flag needs an argument: -{s}", .{name}) catch {
            return error.OutOfMemory;
        };
        const owned = allocating.toOwnedSlice() catch return error.OutOfMemory;
        self.replaceMessage(owned);
        self.emitErrorAndUsage() catch |err| return err;
        return error.MissingValue;
    }

    fn failBadSyntax(self: *FlagSet, argument: []const u8) Error {
        var allocating = std.Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();
        allocating.writer.print("bad flag syntax: {s}", .{argument}) catch {
            return error.OutOfMemory;
        };
        const owned = allocating.toOwnedSlice() catch return error.OutOfMemory;
        self.replaceMessage(owned);
        self.emitErrorAndUsage() catch |err| return err;
        return error.BadSyntax;
    }

    fn handleHelp(self: *FlagSet) Error {
        try self.setMessageLiteral("flag: help requested");
        self.emitUsage() catch |err| return err;
        return error.HelpRequested;
    }

    test "help, custom usage hooks, and disabled output" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        const b = try flag_set.addBool("b", false, "enable b");
        var output = std.Io.Writer.Allocating.init(allocator);
        defer output.deinit();
        flag_set.setOutput(&output.writer);

        const help_usage = "Usage of prog:\n  -b\tenable b\n";
        const h_arguments = [_][]const u8{ "-h", "-b" };
        try std.testing.expectError(error.HelpRequested, flag_set.parse(&h_arguments));
        try std.testing.expectEqualStrings(help_usage, output.written());
        try std.testing.expectEqualStrings("flag: help requested", flag_set.message().?);
        try std.testing.expectEqual(@as(usize, 1), flag_set.args().len);
        try std.testing.expectEqualStrings("-b", flag_set.args()[0]);
        try std.testing.expect(!b.*);

        output.clearRetainingCapacity();
        const help_arguments = [_][]const u8{"-help"};
        try std.testing.expectError(error.HelpRequested, flag_set.parse(&help_arguments));
        try std.testing.expectEqualStrings(help_usage, output.written());
        try std.testing.expectEqualStrings("flag: help requested", flag_set.message().?);
        try std.testing.expectEqual(@as(usize, 0), flag_set.args().len);

        flag_set.setUsage(writeCustomUsage);
        output.clearRetainingCapacity();
        const unknown_arguments = [_][]const u8{ "-bogus", "tail" };
        try std.testing.expectError(error.UnknownFlag, flag_set.parse(&unknown_arguments));
        try std.testing.expectEqualStrings(
            "flag provided but not defined: -bogus\ncustom usage\n",
            output.written(),
        );
        try std.testing.expectEqual(@as(usize, 1), flag_set.args().len);
        try std.testing.expectEqualStrings("tail", flag_set.args()[0]);

        output.clearRetainingCapacity();
        try std.testing.expectError(error.HelpRequested, flag_set.parse(&help_arguments));
        try std.testing.expectEqualStrings("custom usage\n", output.written());
        try std.testing.expectEqualStrings("flag: help requested", flag_set.message().?);

        var named_set = try FlagSet.init(allocator, "prog");
        defer named_set.deinit();
        const h_flag = try named_set.addBool("h", false, "literal h flag");
        const literal_h = [_][]const u8{"-h"};
        try named_set.parse(&literal_h);
        try std.testing.expect(h_flag.*);
        try std.testing.expectEqual(@as(usize, 0), named_set.args().len);

        flag_set.setOutput(null);
        const no_output_arguments = [_][]const u8{"-missing"};
        try std.testing.expectError(error.UnknownFlag, flag_set.parse(&no_output_arguments));
        try std.testing.expectEqualStrings(
            "flag provided but not defined: -missing",
            flag_set.message().?,
        );
        try flag_set.printUsage();
        try flag_set.printDefaults();
    }

    pub fn printUsage(self: *FlagSet) Error!void {
        const writer = self.output orelse return;
        if (self.name.len == 0) {
            writer.writeAll("Usage:\n") catch return error.WriteFailed;
        } else {
            writer.print("Usage of {s}:\n", .{self.name}) catch return error.WriteFailed;
        }
        try self.writeDefaults(writer);
    }

    pub fn printDefaults(self: *FlagSet) Error!void {
        const writer = self.output orelse return;
        try self.writeDefaults(writer);
    }

    test "print defaults matches Go layout and quoting" {
        const allocator = std.testing.allocator;
        var flag_set = try FlagSet.init(allocator, "prog");
        defer flag_set.deinit();

        _ = try flag_set.addBool("b", false, "enable b");
        _ = try flag_set.addInt("count", 3, "count `times`");
        _ = try flag_set.addDuration("delay", 0, "wait");
        _ = try flag_set.addString("name", "world", "name to greet");
        _ = try flag_set.addFloat("ratio", 1.5, "ratio");
        _ = try flag_set.addUint("u", 0, "unsigned");

        var output = std.Io.Writer.Allocating.init(allocator);
        defer output.deinit();
        flag_set.setOutput(&output.writer);

        try flag_set.printDefaults();
        try std.testing.expectEqualStrings(sample_defaults, output.written());

        output.clearRetainingCapacity();
        try flag_set.printUsage();
        try std.testing.expectEqualStrings(sample_usage, output.written());

        var quoted_set = try FlagSet.init(allocator, "q");
        defer quoted_set.deinit();
        _ = try quoted_set.addString(
            "out",
            "a\"b\\\n\x01\x7f\xff",
            "write `file`\nmore",
        );

        var quoted_output = std.Io.Writer.Allocating.init(allocator);
        defer quoted_output.deinit();
        quoted_set.setOutput(&quoted_output.writer);
        try quoted_set.printDefaults();
        try std.testing.expectEqualStrings(
            "  -out file\n" ++
                "    \twrite file\n" ++
                "    \tmore (default \"a\\\"b\\\\\\n\\x01\\x7f\\xff\")\n",
            quoted_output.written(),
        );
    }

    fn writeDefaults(self: *FlagSet, writer: *std.Io.Writer) Error!void {
        const count = self.flags.count();
        if (count == 0) return;

        const flags = self.allocator.alloc(*Flag, count) catch return error.OutOfMemory;
        defer self.allocator.free(flags);
        var index: usize = 0;
        var it = self.flags.iterator();
        while (it.next()) |entry| {
            flags[index] = entry.value_ptr.*;
            index += 1;
        }

        std.mem.sort(*Flag, flags, {}, struct {
            fn lessThan(_: void, a: *Flag, b: *Flag) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);

        for (flags) |flag| {
            self.writeFlagDefault(writer, flag) catch return error.WriteFailed;
        }
    }

    /// Writes one flag entry using Go's `PrintDefaults` layout, including
    /// backquoted placeholders, multi-line usage indentation, and default
    /// quoting/omission rules.
    fn writeFlagDefault(self: *FlagSet, writer: *std.Io.Writer, flag: *Flag) std.Io.Writer.Error!void {
        _ = self;
        try writer.writeAll("  -");
        try writer.writeAll(flag.name);

        var display_name: []const u8 = "";
        var prefix = flag.usage;
        var quoted_name: ?[]const u8 = null;
        var suffix: []const u8 = "";
        if (std.mem.indexOfScalar(u8, flag.usage, '`')) |open_index| {
            if (std.mem.indexOfScalarPos(u8, flag.usage, open_index + 1, '`')) |close_index| {
                quoted_name = flag.usage[open_index + 1 .. close_index];
                display_name = quoted_name.?;
                prefix = flag.usage[0..open_index];
                suffix = flag.usage[close_index + 1 ..];
            }
        }
        if (quoted_name == null) {
            if (flag.value.isBoolFlag()) {
                display_name = "";
            } else if (flag.type_name.len > 0) {
                display_name = flag.type_name;
            } else {
                display_name = "value";
            }
        }

        if (display_name.len > 0) {
            try writer.writeByte(' ');
            try writer.writeAll(display_name);
        }

        const line_length = 3 + flag.name.len + if (display_name.len > 0) 1 + display_name.len else 0;
        if (line_length <= 4) {
            try writer.writeByte('\t');
        } else {
            try writer.writeAll("\n    \t");
        }

        if (quoted_name) |name| {
            try writeUsageText(writer, prefix);
            try writeUsageText(writer, name);
            try writeUsageText(writer, suffix);
        } else {
            try writeUsageText(writer, flag.usage);
        }

        if (!flag.is_zero_default) {
            try writer.writeAll(" (default ");
            if (flag.is_string) {
                try writeQuote(writer, flag.def_value);
            } else {
                try writer.writeAll(flag.def_value);
            }
            try writer.writeByte(')');
        }
        try writer.writeByte('\n');
    }
};

/// Maps arbitrary value callback errors to the public `Error` set.
fn classifyValueError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.OutOfRange => error.OutOfRange,
        else => error.InvalidValue,
    };
}

fn valueErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidValue => "parse error",
        error.OutOfRange => "value out of range",
        error.OutOfMemory => "out of memory",
        error.WriteFailed => "write failed",
        else => @errorName(err),
    };
}

/// Writes Go-compatible quoted text for defaults and diagnostics.
fn writeQuote(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c < 0x80) {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                0x07 => try writer.writeAll("\\a"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x0B => try writer.writeAll("\\v"),
                else => {
                    if (c < 0x20 or c == 0x7F) {
                        try writeHexByte(writer, c);
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
            i += 1;
            continue;
        }

        const sequence_length = std.unicode.utf8ByteSequenceLength(c) catch {
            try writeHexByte(writer, c);
            i += 1;
            continue;
        };
        if (i + sequence_length > text.len) {
            try writeHexByte(writer, c);
            i += 1;
            continue;
        }
        const sequence = text[i .. i + sequence_length];
        const codepoint = std.unicode.utf8Decode(sequence) catch {
            try writeHexByte(writer, c);
            i += 1;
            continue;
        };
        if (isNonPrintable(codepoint)) {
            try writeUnicodeEscape(writer, codepoint);
        } else {
            try writer.writeAll(sequence);
        }
        i += sequence_length;
    }
    try writer.writeByte('"');
}

fn writeHexByte(writer: *std.Io.Writer, c: u8) std.Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    try writer.writeAll("\\x");
    try writer.writeByte(hex[c >> 4]);
    try writer.writeByte(hex[c & 0x0F]);
}

fn isNonPrintable(codepoint: u21) bool {
    return (codepoint >= 0x80 and codepoint <= 0x9F) or
        codepoint == 0xA0 or codepoint == 0xAD or
        codepoint == 0x1680 or
        (codepoint >= 0x2000 and codepoint <= 0x200F) or
        (codepoint >= 0x2028 and codepoint <= 0x202F) or
        (codepoint >= 0x205F and codepoint <= 0x206F) or
        codepoint == 0x3000 or
        codepoint == 0xFEFF or
        (codepoint >= 0xFFF9 and codepoint <= 0xFFFB);
}

fn writeUnicodeEscape(writer: *std.Io.Writer, codepoint: u21) std.Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    if (codepoint <= 0xFFFF) {
        try writer.writeAll("\\u");
        const value: u32 = codepoint;
        try writer.writeByte(hex[(value >> 12) & 0x0F]);
        try writer.writeByte(hex[(value >> 8) & 0x0F]);
        try writer.writeByte(hex[(value >> 4) & 0x0F]);
        try writer.writeByte(hex[value & 0x0F]);
    } else {
        try writer.writeAll("\\U");
        const value: u32 = codepoint;
        var shift: u5 = 28;
        while (true) {
            try writer.writeByte(hex[(value >> shift) & 0x0F]);
            if (shift == 0) break;
            shift -= 4;
        }
    }
}

/// Writes usage text, indenting continuation lines like Go's `PrintDefaults`.
fn writeUsageText(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |c, index| {
        if (c != '\n') continue;
        try writer.writeAll(text[start .. index + 1]);
        try writer.writeAll("    \t");
        start = index + 1;
    }
    try writer.writeAll(text[start..]);
}

const CustomFailure = error{
    CustomFailure,
    OutOfRange,
    OutOfMemory,
};

/// Test double that exercises custom `Value` callbacks, failures, booleans, and
/// zero-default overrides.
const CustomValue = struct {
    value: []const u8,
    set_calls: usize = 0,
    failure: ?CustomFailure = null,
    boolean: bool = false,
    zero_override: ?bool = null,

    const vtable: Value.VTable = .{
        .set = set,
        .string = string,
        .is_bool_flag = isBoolFlag,
        .is_zero_default = isZeroDefault,
    };

    fn set(ptr: *anyopaque, text: []const u8) anyerror!void {
        const self: *CustomValue = @ptrCast(@alignCast(ptr));
        self.set_calls += 1;
        if (self.failure) |failure| return failure;
        self.value = text;
    }

    fn string(ptr: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *CustomValue = @ptrCast(@alignCast(ptr));
        try writer.writeAll(self.value);
    }

    fn isBoolFlag(ptr: *anyopaque) bool {
        const self: *CustomValue = @ptrCast(@alignCast(ptr));
        return self.boolean;
    }

    fn isZeroDefault(ptr: *anyopaque, def_value: []const u8) bool {
        const self: *CustomValue = @ptrCast(@alignCast(ptr));
        if (self.zero_override) |zero| return zero;
        return def_value.len == 0;
    }

    fn toValue(self: *CustomValue) Value {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "custom values parse, render defaults, and classify errors" {
    const allocator = std.testing.allocator;
    var set = try FlagSet.init(allocator, "prog");
    defer set.deinit();

    var custom = CustomValue{ .value = "initial" };
    try set.addVar("custom", "a custom `value`", custom.toValue());

    const flag = set.lookup("custom").?;
    try std.testing.expectEqualStrings("initial", flag.def_value);
    try std.testing.expectEqualStrings("", flag.type_name);
    try std.testing.expect(!flag.is_string);
    try std.testing.expect(!flag.is_zero_default);
    try std.testing.expect(!flag.value.isBoolFlag());
    try std.testing.expectEqual(@as(usize, 0), custom.set_calls);

    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    set.setOutput(&output.writer);
    try set.printDefaults();
    try std.testing.expectEqualStrings(
        "  -custom value\n" ++
            "    \ta custom value (default initial)\n",
        output.written(),
    );

    output.clearRetainingCapacity();
    const arguments = [_][]const u8{ "-custom", "next" };
    try set.parse(&arguments);
    try std.testing.expectEqual(@as(usize, 1), custom.set_calls);
    try std.testing.expectEqualStrings("next", custom.value);
    try std.testing.expect(set.visited("custom"));
    try std.testing.expectEqual(@as(usize, 1), set.visitedCount());

    custom.failure = error.OutOfRange;
    try std.testing.expectError(error.OutOfRange, set.set("custom", "bad"));
    try std.testing.expectEqualStrings("next", custom.value);
    try std.testing.expectEqual(@as(usize, 2), custom.set_calls);

    output.clearRetainingCapacity();
    custom.failure = error.CustomFailure;
    const failed_args = [_][]const u8{ "-custom", "bad", "tail" };
    try std.testing.expectError(error.InvalidValue, set.parse(&failed_args));
    try std.testing.expectEqualStrings("next", custom.value);
    try std.testing.expectEqualStrings(
        "invalid value \"bad\" for flag -custom: CustomFailure",
        set.message().?,
    );
    try std.testing.expectEqualStrings(
        "invalid value \"bad\" for flag -custom: CustomFailure\n" ++
            "Usage of prog:\n" ++
            "  -custom value\n" ++
            "    \ta custom value (default initial)\n",
        output.written(),
    );
    try std.testing.expectEqual(@as(usize, 1), set.args().len);
    try std.testing.expectEqualStrings("tail", set.args()[0]);
}

test "custom values handle implicit booleans and zero-default overrides" {
    const allocator = std.testing.allocator;
    var set = try FlagSet.init(allocator, "prog");
    defer set.deinit();

    var boolean = CustomValue{ .value = "off", .boolean = true };
    try set.addVar("boolish", "bool-ish", boolean.toValue());
    try std.testing.expect(set.lookup("boolish").?.value.isBoolFlag());

    const implicit = [_][]const u8{"-boolish"};
    try set.parse(&implicit);
    try std.testing.expectEqualStrings("true", boolean.value);
    try std.testing.expect(set.visited("boolish"));

    boolean.failure = error.CustomFailure;
    const failing_bool = [_][]const u8{"-boolish"};
    try std.testing.expectError(error.InvalidValue, set.parse(&failing_bool));
    try std.testing.expectEqualStrings(
        "invalid boolean flag boolish: CustomFailure",
        set.message().?,
    );
    try std.testing.expectEqualStrings("true", boolean.value);

    var omitted = CustomValue{ .value = "", .zero_override = true };
    var forced = CustomValue{ .value = "nonzero", .zero_override = true };
    var empty_shown = CustomValue{ .value = "", .zero_override = false };
    try set.addVar("omitted", "omitted", omitted.toValue());
    try set.addVar("forced", "forced", forced.toValue());
    try set.addVar("empty", "empty", empty_shown.toValue());

    try std.testing.expect(set.lookup("omitted").?.is_zero_default);
    try std.testing.expect(set.lookup("forced").?.is_zero_default);
    try std.testing.expect(!set.lookup("empty").?.is_zero_default);

    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    set.setOutput(&output.writer);
    try set.printDefaults();
    try std.testing.expectEqualStrings(
        "  -boolish\n" ++
            "    \tbool-ish (default off)\n" ++
            "  -empty value\n" ++
            "    \tempty (default )\n" ++
            "  -forced value\n" ++
            "    \tforced\n" ++
            "  -omitted value\n" ++
            "    \tomitted\n",
        output.written(),
    );
}

fn writeCustomUsage(set: *FlagSet) Error!void {
    const writer = set.output orelse return;
    writer.writeAll("custom usage\n") catch return error.WriteFailed;
}

const sample_defaults =
    "  -b\tenable b\n" ++
    "  -count times\n" ++
    "    \tcount times (default 3)\n" ++
    "  -delay duration\n" ++
    "    \twait\n" ++
    "  -name string\n" ++
    "    \tname to greet (default \"world\")\n" ++
    "  -ratio float\n" ++
    "    \tratio (default 1.5)\n" ++
    "  -u uint\n" ++
    "    \tunsigned\n";

const sample_usage = "Usage of prog:\n" ++ sample_defaults;
