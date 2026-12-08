// SPDX-License-Identifier: Apache-2.0
const std = @import("std");
const command = @import("command.zig");
const prepare = @import("prepare.zig");

fn usage(stderr: *std.Io.Writer) !void {
    try stderr.writeAll(
        "usage: mtsd --validate <mts.conf>\n" ++
            "       mtsd apply <mts.conf>\n" ++
            "       mtsd run <mts.conf> [--state <dir>]\n",
    );
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};
    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const stderr = &stderr_file.interface;
    defer stderr.flush() catch {};
    const with_state = args.len == 5 and std.mem.eql(u8, args[1], "run") and std.mem.eql(u8, args[3], "--state");
    if (args.len != 3 and !with_state) {
        try usage(stderr);
        return error.InvalidArguments;
    }
    if (std.mem.eql(u8, args[1], "--validate")) return command.validate(init.io, allocator, args[2], stdout, stderr);
    const apply_once = std.mem.eql(u8, args[1], "apply");
    const run = std.mem.eql(u8, args[1], "run");
    if (!apply_once and !run) {
        try usage(stderr);
        return error.InvalidArguments;
    }

    const path = if (with_state) try prepare.prepare(init.io, allocator, args[2], args[4], "/proc/self/exe", stderr) else args[2];
    const loaded = try command.loadAndValidate(init.io, allocator, path, stderr);
    defer loaded.deinit();
    return command.applyConfig(init.io, allocator, loaded, run, stdout, stderr);
}
