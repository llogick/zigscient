//! Runtime config-format check for the Zigscient ↔ runtime-zig boundary.
//!
//! The runtime zig's configurer serializes `std.Build.Configuration` with the
//! runtime's own std; zigscient reads it back with its vendored std. Before
//! Maker runs are allowed, the fingerprint of the runtime's serialization
//! graph (computed by config_format_probe.zig) is compared with the vendored
//! one:
//!
//! - `match`: layouts are identical — a configuration cache file written by
//!   either std is safe for the other to read.
//! - `mismatch`: the runtime zig writes a format this build cannot read; the
//!   caller disables build-system support and tells the user.
//! - `unverified`: the probe could not be compiled/run (host zig rejected it,
//!   I/O failed, output unparseable). Compatibility is unknown; the caller's
//!   semver gate still applies.
//!
//! The probe is compiled and run at most once per (zig version, expected
//! fingerprint) pair: both outcomes are recorded as a file in the global
//! cache directory, so the steady-state cost is one file read. The probe's
//! source is embedded in this binary and staged into the global cache
//! directory; nothing outside that stage directory is touched.

const std = @import("std");
const config_format_probe = @import("config_format_probe.zig");

const log = std.log.scoped(.ls_config_probe);

/// Fingerprint of the vendored `std.Build.Configuration` serialization graph,
/// evaluated at comptime against the std this build reads with (the walk's
/// branch quota is raised inside the probe).
pub const expected_fingerprint: u64 = config_format_probe.configFormatFingerprint();

pub const Result = enum {
    /// Runtime fingerprint equals the expected one.
    match,
    /// Runtime fingerprint differs: the runtime zig serializes `Configuration`
    /// in a format this build cannot read.
    mismatch,
    /// The probe could not be run to completion; compatibility is unknown.
    unverified,
};

/// Stage directory (relative to the global cache directory) holding the probe
/// source, its executable, its compile cache, and the recorded results.
/// Deleting it is always safe; the next check re-stages.
const stage_dir = "zigscient-config-format";
const probe_src_name = "config_format_probe.zig";
const probe_exe_name = "config_format_probe";

pub const Options = struct {
    zig_exe_path: []const u8,
    /// The runtime zig's std directory — the same lib the configurer is
    /// compiled with, so the probe measures the std that actually writes the
    /// configuration cache.
    zig_lib_dir: []const u8,
    zig_version: std.SemanticVersion,
    global_cache_dir: std.Build.Cache.Directory,
};

pub fn check(
    io: std.Io,
    allocator: std.mem.Allocator,
    options: Options,
) error{ Canceled, OutOfMemory }!Result {
    const dir = options.global_cache_dir;
    const handle = dir.handle;

    handle.createDirPath(io, stage_dir) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.warn("config format probe: could not create stage directory '{s}': {}", .{ stage_dir, err });
            return .unverified;
        },
    };

    const src_path = try dir.join(allocator, &.{ stage_dir, probe_src_name });
    defer allocator.free(src_path);
    const exe_path = try dir.join(allocator, &.{ stage_dir, probe_exe_name });
    defer allocator.free(exe_path);
    const zig_cache_path = try dir.join(allocator, &.{ stage_dir, "zig-cache" });
    defer allocator.free(zig_cache_path);

    // Result cache: one file per (zig version, expected fingerprint) pair,
    // holding the fingerprint the runtime's std produced. Both `match` and
    // `mismatch` outcomes are recorded, so a mismatched zig does not pay for
    // a compile+run on every settings resolve.
    const result_name = try std.fmt.allocPrint(
        allocator,
        "config-format-{f}-{x}.txt",
        .{ options.zig_version, expected_fingerprint },
    );
    defer allocator.free(result_name);
    const result_rel_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}",
        .{ stage_dir, result_name },
    );
    defer allocator.free(result_rel_path);
    const src_rel_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}",
        .{ stage_dir, probe_src_name },
    );
    defer allocator.free(src_rel_path);

    if (handle.readFileAlloc(io, result_rel_path, allocator, .limited(64))) |contents| {
        defer allocator.free(contents);
        // A missing or corrupt entry is a cache miss: fall through and re-probe.
        if (parseFingerprint(std.mem.trim(u8, contents, " \r\n"))) |actual| {
            return if (actual == expected_fingerprint) .match else .mismatch;
        }
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    // Miss: (re)stage the embedded source, compile it with the runtime zig,
    // run it, and record the fingerprint it reports.
    handle.writeFile(io, .{
        .sub_path = src_rel_path,
        .data = @embedFile("config_format_probe.zig"),
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.warn("config format probe: could not stage '{s}': {}", .{ probe_src_name, err });
            return .unverified;
        },
    };

    var compile_argv: std.ArrayList([]const u8) = .empty;
    defer compile_argv.deinit(allocator);
    try compile_argv.appendSlice(allocator, &.{
        options.zig_exe_path,
        "build-exe",
        src_path,
        "--zig-lib-dir",
        options.zig_lib_dir,
        "-ODebug",
    });
    // The output path must be attached with '=': a bare `-femit-bin` does
    // not consume the following argument, so the extension-less exe path
    // would be parsed as a positional source file and rejected.
    const emit_flag = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{exe_path});
    defer allocator.free(emit_flag);
    try compile_argv.append(allocator, emit_flag);
    try compile_argv.appendSlice(allocator, &.{ "--cache-dir", zig_cache_path });
    const compile = std.process.run(allocator, io, .{
        .argv = compile_argv.items,
        .reserve_amount = 4 * 1024 * 1024,
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("config format probe: could not run '{s}': {}", .{ compile_argv.items[0], err });
            return .unverified;
        },
    };
    defer allocator.free(compile.stdout);
    defer allocator.free(compile.stderr);
    if (!exitedZero(compile.term)) {
        log.warn("config format probe: '{s} build-exe' failed ({f}): {s}", .{
            compile_argv.items[0], compile.term, std.mem.trim(u8, compile.stderr, " \r\n"),
        });
        return .unverified;
    }

    const run = std.process.run(allocator, io, .{
        .argv = &.{exe_path},
        .reserve_amount = 64 * 1024,
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("config format probe: could not run '{s}': {}", .{ exe_path, err });
            return .unverified;
        },
    };
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    if (!exitedZero(run.term)) {
        log.warn("config format probe: '{s}' failed ({f}): {s}", .{
            exe_path, run.term, std.mem.trim(u8, run.stderr, " \r\n"),
        });
        return .unverified;
    }

    const trimmed_stdout = std.mem.trim(u8, run.stdout, " \r\n");
    const actual = parseFingerprint(trimmed_stdout) orelse {
        log.warn("config format probe: '{s}' produced unparseable output: '{s}'", .{ exe_path, trimmed_stdout });
        return .unverified;
    };

    // Record the outcome; a failed write only costs the next resolve its
    // cache hit, so it does not change the result.
    const result_data = try std.fmt.allocPrint(allocator, "{x}\n", .{actual});
    defer allocator.free(result_data);
    handle.writeFile(io, .{
        .sub_path = result_rel_path,
        .data = result_data,
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.warn("config format probe: could not record result '{s}': {}", .{ result_rel_path, err });
        },
    };

    return if (actual == expected_fingerprint) .match else .mismatch;
}

fn exitedZero(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn parseFingerprint(text: []const u8) ?u64 {
    return std.fmt.parseInt(u64, text, 16) catch null;
}

const testing = std.testing;

test "config format check: expected fingerprint is the probe's own" {
    // Guards against the check module and the embedded probe drifting apart:
    // the comptime expectation must be exactly what the probe binary prints.
    try testing.expect(expected_fingerprint != 0);
    try testing.expectEqual(
        config_format_probe.configFormatFingerprint(),
        expected_fingerprint,
    );
}

test "config format check: fingerprint parsing" {
    try testing.expectEqual(@as(?u64, 0x0), parseFingerprint("0"));
    try testing.expectEqual(@as(?u64, 0xdead_beef), parseFingerprint("deadbeef"));
    try testing.expectEqual(@as(?u64, 0xf0dd_464d_639f_448a), parseFingerprint("f0dd464d639f448a"));
    try testing.expectEqual(@as(?u64, null), parseFingerprint(""));
    try testing.expectEqual(@as(?u64, null), parseFingerprint("not hex"));
    // `parseInt` tolerates '_' separators; harmless here since the probe
    // prints plain hex.
    try testing.expectEqual(@as(?u64, 0x1000), parseFingerprint("1_000"));
}
