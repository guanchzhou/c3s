const std = @import("std");
const App = @import("App.zig").App;
const Cli = @import("cli.zig");
const Logger = @import("core/logger.zig");
const panic_hook = @import("panic_hook.zig");
const runtime = @import("core/runtime.zig");
const sys = @import("core/sys.zig");
const task15 = @import("task15_diagnostics.zig");
const DuckDbService = @import("services/DuckDbService.zig").DuckDbService;
const duckdb_service = @import("services/DuckDbService.zig");
const posix = std.posix;

/// Suppress debug/info spam from dependencies on stderr; c3s logs to file.
/// This affects ALL std.log calls in the entire program (including dependencies).
pub const std_options: std.Options = .{
    .log_level = .err,
};

pub const panic = std.debug.FullPanic(panic_hook.panic);

// Zig 0.16: the runtime provides a std.process.Init with a managed allocator,
// a std.Io (thread pool + leak checking in debug), and command-line args.
// We publish the io globally via runtime.io so leaf modules can reach it.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    runtime.set(init.io);

    defer {
        // The runtime deinits its debug allocator AFTER main returns and prints
        // any leak report to stderr. Redirect stderr to /dev/null on exit so it
        // doesn't pollute the TUI (leaks are captured in c3s.log). posix-only so
        // it stays valid after the runtime's io is torn down.
        if (sys.openWrite("/dev/null")) |fd| {
            sys.dup2(fd, posix.STDERR_FILENO);
            sys.close(fd);
        }
    }

    // Parse command line arguments
    const config = Cli.parseArgs(init.minimal.args, allocator) catch |err| {
        // parseArgs already explained an unsupported flag.
        // Use std.log.err here because Logger might not be fully initialized or might be corrupted.
        if (err != error.UnsupportedFlag) std.log.err("Failed to parse arguments: {}", .{err});
        std.process.exit(1);
    };
    if (config.task15_preflight) {
        task15.printPreflight();
        return;
    }
    if (config.sql_query) |sql| {
        const format = duckdb_service.OutputFormat.parse(config.sql_format) orelse {
            std.debug.print("c3s sql: unsupported format '{s}' (expected table, json, csv, markdown, or jsonl)\n", .{config.sql_format});
            std.process.exit(1);
        };
        var svc = DuckDbService.init(allocator);
        defer svc.deinit();
        if (!svc.available()) {
            std.debug.print("c3s sql: {s}\n", .{duckdb_service.missing_hint});
            std.process.exit(1);
        }
        var res = (if (config.sql_input) |input_path|
            svc.queryFile(input_path, sql, .{ .format = format })
        else
            svc.query(sql, .{ .format = format })) catch |err| {
            std.debug.print("c3s sql failed: {t}\n", .{err});
            std.process.exit(1);
        };
        defer res.deinit(allocator);

        if (res.stdout.len > 0) {
            std.Io.File.stdout().writeStreamingAll(init.io, res.stdout) catch {};
        }
        if (res.stderr.len > 0) {
            std.Io.File.stderr().writeStreamingAll(init.io, res.stderr) catch {};
        }
        if (!res.ok) std.process.exit(res.exit_code);
        return;
    }
    if (config.task15_generate_manifest) {
        task15.printManifest(
            allocator,
            init.io,
            config.context orelse return error.DiagnosticRequiresExplicitContext,
            config.kubeconfig,
        ) catch |err| {
            std.debug.print("Task 15 manifest generation failed: {t}\n", .{err});
            std.process.exit(1);
        };
        return;
    }
    if (config.task15_live) {
        task15.validateManifest(
            allocator,
            init.io,
            config.task15_manifest_path orelse return error.Task15ManifestRequired,
            config.context orelse return error.DiagnosticRequiresExplicitContext,
            config.kubeconfig,
        ) catch |err| {
            std.debug.print("Task 15 manifest validation failed: {t}\n", .{err});
            std.process.exit(1);
        };
        task15.setLiveMode(true);
    }
    defer if (config.task15_live) task15.setLiveMode(false);

    // Initialize logging
    const log_level = if (std.mem.eql(u8, config.log_level, "debug")) Logger.LogLevel.debug else if (std.mem.eql(u8, config.log_level, "warn")) Logger.LogLevel.warn else if (std.mem.eql(u8, config.log_level, "error")) Logger.LogLevel.err else Logger.LogLevel.info;

    try Logger.initGlobalLoggerAt(log_level, config.log_file);
    defer Logger.deinitGlobalLogger();

    // Setup panic hook to log panics to file
    if (Logger.getLogFilePath()) |log_path| {
        panic_hook.setup(log_path);
    }

    Logger.info("C3S starting up...", .{});

    // Initialize the TUI application with config
    var app = try App.init(allocator, config);
    defer app.deinit();

    // Run the main application loop
    try app.run();
}
