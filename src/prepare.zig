// SPDX-License-Identifier: Apache-2.0
const std = @import("std");
const calibrate = @import("calibrate.zig");
const config = @import("config.zig");
const linux = std.os.linux;

pub const max_config_bytes = 1024 * 1024;
pub const max_program_bytes = 256 * 1024 * 1024;
pub const calibrated_name = "mts.conf";
pub const stamp_name = "calibrated-by";

fn ok(result: usize) bool {
    return linux.errno(result) == .SUCCESS;
}

fn makeDir(allocator: std.mem.Allocator, path: []const u8) !void {
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    switch (linux.errno(linux.mkdirat(linux.AT.FDCWD, z, 0o755))) {
        .SUCCESS, .EXIST => {},
        else => return error.StateDirUnavailable,
    }
}

fn remove(allocator: std.mem.Allocator, path: []const u8) void {
    const z = allocator.dupeZ(u8, path) catch return;
    defer allocator.free(z);
    _ = linux.unlinkat(linux.AT.FDCWD, z, 0);
}

fn rename(allocator: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    const from_z = try allocator.dupeZ(u8, from);
    defer allocator.free(from_z);
    const to_z = try allocator.dupeZ(u8, to);
    defer allocator.free(to_z);
    if (!ok(linux.renameat(linux.AT.FDCWD, from_z, linux.AT.FDCWD, to_z))) return error.RenameFailed;
}

fn statOf(path: [:0]const u8) ?linux.Statx {
    var st: linux.Statx = undefined;
    if (!ok(linux.statx(linux.AT.FDCWD, path, 0, .{ .MODE = true, .SIZE = true }, &st))) return null;
    return st;
}

fn exists(allocator: std.mem.Allocator, path: []const u8) bool {
    const z = allocator.dupeZ(u8, path) catch return false;
    defer allocator.free(z);
    return ok(linux.faccessat(linux.AT.FDCWD, z, linux.F_OK, 0));
}

pub fn provision(allocator: std.mem.Allocator, cfg: *const config.Config, stderr: *std.Io.Writer) !void {
    for (cfg.tiers[0..cfg.tier_count]) |tier| {
        if (tier.provider.len == 0) continue;
        const path = try allocator.dupeZ(u8, tier.provider);
        defer allocator.free(path);
        const created = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
        switch (linux.errno(created)) {
            .SUCCESS => {},
            .EXIST => continue,
            else => |err| {
                try stderr.print("tier {s}: cannot create provider {s}: {s}\n", .{ tier.name, tier.provider, @tagName(err) });
                continue;
            },
        }
        const fd: i32 = @intCast(created);
        defer _ = linux.close(fd);
        if (!ok(linux.ftruncate(fd, @intCast(tier.capacity_bytes)))) {
            try stderr.print("tier {s}: cannot size provider {s}\n", .{ tier.name, tier.provider });
        }
    }
}

pub fn stamp(io: std.Io, allocator: std.mem.Allocator, program: []const u8, input: []const u8) ![64]u8 {
    const binary = try std.Io.Dir.cwd().readFileAlloc(io, program, allocator, .limited(max_program_bytes));
    defer allocator.free(binary);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(binary);
    hasher.update(input);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn stampMatches(io: std.Io, allocator: std.mem.Allocator, path: []const u8, want: []const u8) bool {
    const found = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256)) catch return false;
    defer allocator.free(found);
    return std.mem.eql(u8, std.mem.trim(u8, found, " \t\r\n"), want);
}

fn calibrated(allocator: std.mem.Allocator, input: []const u8, cfg: *const config.Config, label: []const u8, stderr: *std.Io.Writer) ![]u8 {
    var output = try allocator.dupe(u8, input);
    for (cfg.tiers[0..cfg.tier_count]) |tier| {
        if (tier.provider.len == 0) continue;
        const provider = try allocator.dupeZ(u8, tier.provider);
        defer allocator.free(provider);
        const m = calibrate.measure(allocator, provider) catch |err| {
            try stderr.print("tier {s}: calibration failed: {s}\n", .{ tier.name, @errorName(err) });
            return err;
        };
        const next = try calibrate.rewrite(allocator, output, tier.name, m);
        allocator.free(output);
        output = next;
    }
    return calibrate.admit(allocator, output, label, stderr);
}

pub fn prepare(io: std.Io, allocator: std.mem.Allocator, conf_path: []const u8, state_dir: []const u8, program: []const u8, stderr: *std.Io.Writer) ![]const u8 {
    const input = try std.Io.Dir.cwd().readFileAlloc(io, conf_path, allocator, .limited(max_config_bytes));
    const cfg = switch (config.parse(input)) {
        .config => |value| value,
        .diagnostic => |diag| {
            try stderr.print("{s}:{d}: {s}: {s}; not calibrated\n", .{ conf_path, diag.line, @tagName(diag.reason), diag.key });
            return conf_path;
        },
    };
    try makeDir(allocator, state_dir);
    try provision(allocator, &cfg, stderr);

    const calibrated_path = try std.fs.path.join(allocator, &.{ state_dir, calibrated_name });
    const stamp_path = try std.fs.path.join(allocator, &.{ state_dir, stamp_name });
    const want = try stamp(io, allocator, program, input);
    if (exists(allocator, calibrated_path) and stampMatches(io, allocator, stamp_path, &want)) return calibrated_path;

    remove(allocator, calibrated_path);
    remove(allocator, stamp_path);
    const output = calibrated(allocator, input, &cfg, calibrated_path, stderr) catch return conf_path;
    const pending = try std.mem.concat(allocator, u8, &.{ calibrated_path, ".new" });
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pending, .data = output }) catch {
        remove(allocator, pending);
        return conf_path;
    };
    rename(allocator, pending, calibrated_path) catch {
        remove(allocator, pending);
        return conf_path;
    };
    const line = try std.mem.concat(allocator, u8, &.{ &want, "\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stamp_path, .data = line });
    return calibrated_path;
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    dir: std.testing.TmpDir,
    root: []const u8,
    conf: []const u8,
    state: []const u8,
    provider: []const u8,
    capacity: u64,

    fn init(capacity: u64) !Fixture {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const dir = std.testing.tmpDir(.{});
        var cwd: [4096]u8 = undefined;
        const length = linux.getcwd(&cwd, cwd.len);
        if (!ok(length)) return error.NoWorkingDirectory;
        const here = std.mem.sliceTo(&cwd, 0);
        const root = try std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ here, dir.sub_path });
        const provider = try std.fmt.allocPrint(allocator, "{s}/state/cold.img", .{root});
        const conf = try std.fmt.allocPrint(allocator, "{s}/mts.conf", .{root});
        const state = try std.fmt.allocPrint(allocator, "{s}/state", .{root});
        return .{ .arena = arena, .dir = dir, .root = root, .conf = conf, .state = state, .provider = provider, .capacity = capacity };
    }

    fn writeConf(self: *Fixture, io: std.Io, extra: []const u8) !void {
        const text = try std.fmt.allocPrint(self.arena.allocator(),
            \\[MTS]
            \\Version=2
            \\Mode=enforce
            \\
            \\[Tier "cold"]
            \\UUID=018f4a10-0000-7dd2-a400-5104720c0001
            \\Kind=persistent-local-memory
            \\Provider={s}
            \\Flags=fd-scoped
            \\CapacityBytes={d}
            \\ReadLatencyP50NSec=15000
            \\ReadLatencyP99NSec=100000
            \\WriteLatencyP50NSec=20000
            \\WriteLatencyP99NSec=200000
            \\ReadBandwidthBytesPerSec=500000000
            \\WriteBandwidthBytesPerSec=400000000
            \\MaxBatchPages=256
            \\MaxInflightBatches=8
            \\
            \\[Domain "/"]
            \\Mode=enforce
            \\Tiers=dram,cold
            \\FaultServiceP99USec=500
            \\ReuseHorizonUSec=1000000
            \\ReserveCapacityBytes=1048576
            \\ReserveReadBandwidthBytesPerSec=1000
            \\ReserveWriteBandwidthBytesPerSec=1000
            \\ReserveQueueSlots=1
            \\{s}
        , .{ self.provider, self.capacity, extra });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = self.conf, .data = text });
    }

    fn read(self: *Fixture, io: std.Io, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, path, self.arena.allocator(), .limited(max_config_bytes));
    }

    fn deinit(self: *Fixture) void {
        self.dir.cleanup();
        self.arena.deinit();
    }
};

fn discard() std.Io.Writer {
    return std.Io.Writer.fixed(&.{});
}

test "the provider is created sparse at its capacity, calibrated once, and the result reused" {
    const io = std.testing.io;
    var fx = try Fixture.init(4 * calibrate.chunk_bytes);
    defer fx.deinit();
    const allocator = fx.arena.allocator();
    try fx.writeConf(io, "");
    var sink: [4096]u8 = undefined;
    var stderr = std.Io.Writer.fixed(&sink);

    const chosen = try prepare(io, allocator, fx.conf, fx.state, "/proc/self/exe", &stderr);
    const calibrated_path = try std.fs.path.join(allocator, &.{ fx.state, calibrated_name });
    try std.testing.expectEqualStrings(calibrated_path, chosen);

    const provider = try allocator.dupeZ(u8, fx.provider);
    const st = statOf(provider) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 4 * calibrate.chunk_bytes), st.size);
    try std.testing.expectEqual(@as(u16, 0o600), st.mode & 0o777);

    const first = try fx.read(io, calibrated_path);
    try std.testing.expect(std.mem.indexOf(u8, first, "ReadLatencyP50NSec=15000\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "ReadBandwidthBytesPerSec=500000000\n") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, first, "ReadLatencyP99NSec="));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = calibrated_path, .data = "kept\n" });
    const again = try prepare(io, allocator, fx.conf, fx.state, "/proc/self/exe", &stderr);
    try std.testing.expectEqualStrings(calibrated_path, again);
    try std.testing.expectEqualStrings("kept\n", try fx.read(io, calibrated_path));
}

test "a changed configuration is calibrated again" {
    const io = std.testing.io;
    var fx = try Fixture.init(4 * calibrate.chunk_bytes);
    defer fx.deinit();
    const allocator = fx.arena.allocator();
    try fx.writeConf(io, "");
    var stderr = discard();
    const calibrated_path = try prepare(io, allocator, fx.conf, fx.state, "/proc/self/exe", &stderr);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = calibrated_path, .data = "stale\n" });

    try fx.writeConf(io, "# tuned\n");
    const chosen = try prepare(io, allocator, fx.conf, fx.state, "/proc/self/exe", &stderr);
    try std.testing.expectEqualStrings(calibrated_path, chosen);
    const now = try fx.read(io, calibrated_path);
    try std.testing.expect(std.mem.indexOf(u8, now, "stale") == null);
    try std.testing.expect(std.mem.indexOf(u8, now, "# tuned") != null);
}

test "a calibration that fails keeps the shipped configuration and leaves no stamp" {
    const io = std.testing.io;
    var fx = try Fixture.init(4096);
    defer fx.deinit();
    const allocator = fx.arena.allocator();
    try fx.writeConf(io, "");
    var sink: [4096]u8 = undefined;
    var stderr = std.Io.Writer.fixed(&sink);

    const chosen = try prepare(io, allocator, fx.conf, fx.state, "/proc/self/exe", &stderr);
    try std.testing.expectEqualStrings(fx.conf, chosen);
    try std.testing.expect(std.mem.indexOf(u8, stderr.buffered(), "ProviderTooSmall") != null);
    try std.testing.expect(!exists(allocator, try std.fs.path.join(allocator, &.{ fx.state, stamp_name })));
    try std.testing.expect(!exists(allocator, try std.fs.path.join(allocator, &.{ fx.state, calibrated_name })));
}

test "an existing provider is left as it is" {
    const io = std.testing.io;
    var fx = try Fixture.init(4 * calibrate.chunk_bytes);
    defer fx.deinit();
    const allocator = fx.arena.allocator();
    try fx.writeConf(io, "");
    try makeDir(allocator, fx.state);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fx.provider, .data = "x" });
    var stderr = discard();
    _ = try prepare(io, allocator, fx.conf, fx.state, "/proc/self/exe", &stderr);
    const provider = try allocator.dupeZ(u8, fx.provider);
    const st = statOf(provider) orelse return error.TestUnexpectedResult;
    try std.testing.expect(st.size < 4 * calibrate.chunk_bytes);
}
