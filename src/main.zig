const std = @import("std");
const flagz = @import("flagz");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const args = if (argv.len > 0) argv[1..] else argv;

    var set = try flagz.FlagSet.init(init.gpa, argv[0]);
    defer set.deinit();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;
    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;

    set.setOutput(stderr);

    const verbose = try set.addBool("v", false, "enable verbose logging");
    const count = try set.addInt("count", 1, "number of greetings");
    const ratio = try set.addFloat("ratio", 1.0, "greeting scale");
    const delay = try set.addDuration("delay", 0, "delay before greeting");
    const name = try set.addString("name", "world", "name to greet");

    set.parse(args) catch |err| switch (err) {
        error.HelpRequested => {
            stderr.flush() catch {};
            return;
        },
        else => {
            stderr.flush() catch {};
            std.process.exit(2);
        },
    };

    if (verbose.*) {
        try stdout.print("count={d} ratio={d} delay={d} name={s}\n", .{
            count.*, ratio.*, delay.*, name.*,
        });
    }
    var i: i64 = 0;
    while (i < count.*) : (i += 1) {
        try stdout.print("hello, {s}!\n", .{name.*});
    }
    for (set.args()) |arg| {
        try stdout.print("arg: {s}\n", .{arg});
    }
    try stdout.flush();
}
