# flagz

A Zig 0.17.1 port of Go's `flag` package. It is an instance-based
`FlagSet` with typed errors, set-owned storage, Go-compatible parsing and
diagnostics, and support for custom flag values.

## Quick start

Requires Zig 0.17.1.

```sh
zig build test
zig build run -- -v -count 2 -ratio 1.5 -delay 500ms -name Zig
```

The build exposes the library module as `flagz` and builds a demo CLI named
`flagz-demo` from `src/main.zig`.

```zig
const std = @import("std");
const flagz = @import("flagz");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const args = if (argv.len > 0) argv[1..] else argv;
    const name = if (argv.len > 0) argv[0] else "demo";

    var set = try flagz.FlagSet.init(init.gpa, name);
    defer set.deinit();

    const verbose = try set.addBool("v", false, "enable verbose output");
    const count = try set.addInt("count", 1, "number of greetings");
    const greeting = try set.addString("name", "world", "name to greet");

    set.parse(args) catch |err| switch (err) {
        error.HelpRequested => return,
        else => return err,
    };

    if (verbose.*) {
        std.debug.print("greeting {s} x{d}\n", .{ greeting.*, count.* });
    }
}
```

For a complete program that wires stdout/stderr writers and exits on parse
errors, see `src/main.zig`.

## API

### Construction and output

- `FlagSet.init(allocator, name) Error!FlagSet` creates a set and copies
  `name`. The name is used in `Usage of <name>:` output; an empty name prints
  `Usage:`.
- `deinit()` frees every allocation owned by the set. Do not use the set or
  pointers obtained from it afterward.
- `setOutput(writer: ?*std.Io.Writer)` selects where usage and diagnostics are
  written. Passing `null` disables output. The library never flushes or closes
  the writer.
- `setUsage(usage_fn: *const fn (*FlagSet) Error!void)` replaces the default
  usage printer.

### Built-in flags

Each `add*` method allocates a stable binding and returns a pointer to it. Each
`add*Var` method writes the default into caller-provided storage and returns
nothing.

| Registration | Variable registration | Type |
| --- | --- | --- |
| `addBool` | `addBoolVar` | `bool` |
| `addInt` | `addIntVar` | `i64` |
| `addUint` | `addUintVar` | `u64` |
| `addFloat` | `addFloatVar` | `f64` |
| `addDuration` | `addDurationVar` | `i64` nanoseconds |
| `addString` | `addStringVar` | `[]const u8` |

Every registration takes `name`, `default_value`, and `usage`. Registration
can fail with `error.InvalidName`, `error.DuplicateName`, or
`error.OutOfMemory`. A failed registration leaves caller-provided targets
unchanged.

Built-in scalar parsing follows Go's syntax:

- bool: `1`, `0`, `t`, `f`, `T`, `F`, `true`, `false`, and their title/upper
  case variants.
- int/uint: base-0 syntax (`0x`, `0b`, `0o`, leading-`0` octal, decimal) with
  Go underscore rules. Integers are fixed to 64 bits rather than the platform
  `int`/`uint` width.
- float: decimal and hexadecimal Go float syntax, `inf`/`infinity`, `nan`, and
  underscore rules, plus Zig forms: signed `nan` and hexadecimal floats without
  a `p` exponent. Formatting matches Go's shortest `%g` representation.
- duration: Go `time.ParseDuration` syntax (`ns`, `us`, `µs`, `μs`, `ms`,
  `s`, `m`, `h`) and `time.Duration.String()` formatting.
- string: accepted as-is and copied into set-owned storage.

### Custom values

Implement `flagz.Value.VTable` and register with `addVar(name, usage, value)`:

```zig
const std = @import("std");
const flagz = @import("flagz");

const UpperValue = struct {
    allocator: std.mem.Allocator,
    text: []u8,

    const vtable: flagz.Value.VTable = .{
        .set = set,
        .string = string,
    };

    fn set(ptr: *anyopaque, text: []const u8) anyerror!void {
        const self: *UpperValue = @ptrCast(@alignCast(ptr));
        const next = self.allocator.alloc(u8, text.len) catch return error.OutOfMemory;
        for (text, 0..) |c, i| next[i] = std.ascii.toUpper(c);
        self.allocator.free(self.text);
        self.text = next;
    }

    fn string(ptr: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *UpperValue = @ptrCast(@alignCast(ptr));
        try writer.writeAll(self.text);
    }

    fn value(self: *UpperValue) flagz.Value {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

var upper = UpperValue{
    .allocator = allocator,
    .text = try allocator.dupe(u8, "WORLD"),
};
defer allocator.free(upper.text);
try set.addVar("upper", "upper-cased value", upper.value());
```

`Value.VTable` has two required callbacks and two optional callbacks:

- `set(ptr, text) anyerror!void` applies a parsed value. `error.OutOfMemory`
  maps to `error.OutOfMemory`, `error.OutOfRange` maps to
  `error.OutOfRange`, and other errors map to `error.InvalidValue`.
- `string(ptr, writer) std.Io.Writer.Error!void` writes the current value. The
  result is captured at registration as `Flag.def_value`.
- `is_bool_flag(ptr) bool` (optional, default `false`) allows a flag to be
  written without an argument, which supplies `"true"`.
- `is_zero_default(ptr, def_value) bool` (optional, default
  `def_value.len == 0`) controls whether `PrintDefaults` omits
  `(default ...)`.

During diagnostics, custom errors print as `parse error`, `value out of
range`, `out of memory`, or `write failed` for the recognized names above;
other errors print their Zig error name.

### Lookup, visiting, and direct setting

- `lookup(name) ?*Flag` returns the stored flag or `null`.
- `visited(name) bool` and `visitedCount() usize` report flags that were set
  successfully.
- `set(name, text) Error!void` applies a value directly without parsing or
  printing. It returns `error.UnknownFlag` for an unknown name and does not
  change `message()`.
- `args() []const []const u8` returns the unconsumed argument tail after
  parsing. The returned slice borrows the caller's argument array and strings.
- `message() ?[]const u8` returns the latest Go-formatted diagnostic, owned by
  the set. It is valid until the next `parse` call or `deinit`; each `parse`
  clears any previous diagnostic before parsing.

`Flag` exposes `name`, `usage`, `value`, `def_value`, `type_name`,
`is_string`, `is_zero_default`, and `actual`.

### Parsing and diagnostics

`parse(arguments: []const []const u8) Error!void` accepts arguments without
the program name. It supports `-flag`, `--flag`, `-flag=value`, implicit bool
values, `--` as a terminator, and stops at the first non-flag argument.
Undefined `-h` and `-help` print usage and return `error.HelpRequested`.
Repeated calls do not clear values or visited state.

On parse errors, the diagnostic is written to the configured output followed
by a newline and usage (unless output is `null`), retained in `message()`, and
the remainder is available through `args()`.

| Condition | Error | Diagnostic |
| --- | --- | --- |
| undefined flag | `UnknownFlag` | `flag provided but not defined: -name` |
| missing argument | `MissingValue` | `flag needs an argument: -name` |
| malformed token | `BadSyntax` | `bad flag syntax: <argument>` |
| bad value | `InvalidValue` | `invalid value "..." for flag -name: ...` |
| bad bool value | `InvalidValue` | `invalid boolean value "..." for -name: ...` |
| bad implicit bool | `InvalidValue` | `invalid boolean flag name: ...` |
| out of range | `OutOfRange` | `invalid value "..." for flag -name: value out of range` |
| help | `HelpRequested` | usage only; `message()` is `flag: help requested` |
| output write error | `WriteFailed` | write failed |

`printUsage()` and `printDefaults()` write directly to the configured output.
Default output follows Go's layout, including backquoted usage names, string
default quoting, and omission of zero defaults.

## Ownership

- All set allocations use the allocator passed to `init` and are released by
  `deinit`.
- Names, usage strings, and default strings are copied into set storage.
- Values supplied to `addString` and parsed into strings are copied into
  set-owned storage.
- `add*` targets are heap-allocated by the set; `add*Var` targets remain owned
  by the caller.
- `addVar` borrows the custom value pointer. Its memory and lifetime remain the
  caller's responsibility, and it must outlive its use by the set.
- `setOutput` and `setUsage` borrow their arguments.
- The set is not synchronized and should not be mutated concurrently.

## Deliberate differences from Go's `flag`

- This port has no package-level `CommandLine`, no global helper functions,
  and no implicit `os.Exit`. Operations are methods on a `FlagSet`, and parse
  failures return typed errors.
- Flag names that are empty, start with `-`, or contain `=` are rejected with
  `error.InvalidName`. Go permits empty flag names. Duplicate names return
  `error.DuplicateName`; Go panics, and Go may mutate a target before detecting
  the duplicate.
- Failed parsing or setting preserves the previous built-in value, including
  bools. Go's bool value sets the target to false before returning a parse
  error.
- Output write failures return `error.WriteFailed`; Go ignores many writer
  errors in its diagnostic and defaults printers.
- Float parsing also accepts Zig-only forms that Go's `strconv.ParseFloat`
  rejects: signed `nan` (`+nan`/`-nan`) and hexadecimal floats without a `p`
  exponent (`0x1.8`).
- Zero-default detection is controlled by the optional `is_zero_default`
  callback instead of Go's reflection-based heuristic.
- String quoting covers Go-style escapes, invalid UTF-8 bytes, and common
  non-printable Unicode ranges, but does not replicate Go's complete Unicode
  `IsPrint` table.
- Out of scope for this personal port: package-level global API, `Func` and
  `TextVar` helpers, `Visit`/`VisitAll` iteration, and other Go helpers outside
  the `FlagSet` surface listed above.

## Coding style

The code follows [TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md), TigerBeetle's coding style for safety-critical Zig, with an emphasis on explicit invariants, assertions, bounded functions, and simple control flow. Formatting is enforced with `zig fmt`.

## AI-assisted development

This code was developed with AI assistance.

## License

This project is licensed under the GNU General Public License v3.0.
See [LICENSE](LICENSE) for the full license text.
