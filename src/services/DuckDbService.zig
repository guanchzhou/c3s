// SPDX-License-Identifier: Apache-2.0
// Copyright Authors of C3S
//
// Thin c3s service wrapping `klient.duckdb.DuckDbCli` for ad-hoc SQL analytics
// over exported Kubernetes JSON/CSV/Parquet/NDJSON snapshots and c3s table rows.
//
// When to use this:
// - Aggregations, joins, and reporting across exported cluster snapshots
//   (cluster resource inventories, Gateway API / KEDA migration state,
//   cost/metrics exports, or NDJSON log dumps) without standing up a database.
//
// Like `CedarCli.zig`, this shells out to the user's `duckdb` binary instead of
// linking `libduckdb` C++ into c3s, keeping binary size and build times small.

const std = @import("std");
const builtin = @import("builtin");
const klient = @import("klient");
const runtime = @import("../core/runtime.zig");

pub const duckdb = klient.duckdb;
pub const OutputFormat = duckdb.OutputFormat;
pub const QueryOptions = duckdb.QueryOptions;
pub const QueryResult = duckdb.QueryResult;
pub const Error = duckdb.Error;
pub const missing_hint = duckdb.DuckDbCli.missing_hint;

pub const DuckDbService = struct {
    allocator: std.mem.Allocator,
    cli: duckdb.DuckDbCli,

    pub fn init(allocator: std.mem.Allocator) DuckDbService {
        return .{
            .allocator = allocator,
            .cli = duckdb.DuckDbCli.init(allocator, runtime.io()),
        };
    }

    pub fn deinit(self: *DuckDbService) void {
        self.cli.deinit();
    }

    pub fn available(self: *const DuckDbService) bool {
        return self.cli.available();
    }

    pub fn query(self: *DuckDbService, sql: []const u8, opts: QueryOptions) !QueryResult {
        return self.cli.query(sql, opts);
    }

    pub fn queryFile(
        self: *DuckDbService,
        file_path: []const u8,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        return self.cli.queryFile(file_path, sql, opts);
    }

    pub fn queryJson(
        self: *DuckDbService,
        json_payload: []const u8,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        return self.cli.queryJson(json_payload, sql, opts);
    }

    pub fn queryK8sListJson(
        self: *DuckDbService,
        list_json: []const u8,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        return self.cli.queryK8sListJson(list_json, sql, opts);
    }

    pub fn queryResources(
        self: *DuckDbService,
        comptime T: type,
        items: []const T,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        return self.cli.queryResources(T, items, sql, opts);
    }

    /// Serialize tabular c3s view rows (`columns` + `rows`) as a JSON array of
    /// objects, expose it as `TEMP VIEW snapshot`, and execute `sql`.
    pub fn queryTableRows(
        self: *DuckDbService,
        columns: []const []const u8,
        rows: []const []const []const u8,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        const json_payload = try serializeTableRowsJson(self.allocator, columns, rows);
        defer self.allocator.free(json_payload);
        return self.cli.queryJson(json_payload, sql, opts);
    }

    pub fn exportJsonToParquet(
        self: *DuckDbService,
        json_payload: []const u8,
        parquet_path: []const u8,
    ) !QueryResult {
        return self.cli.exportJsonToParquet(json_payload, parquet_path);
    }
};

/// Encode tabular string cells into a JSON array of objects (`[{col: cell, ...}]`)
/// suitable for `read_json_auto` in DuckDB.
pub fn serializeTableRowsJson(
    allocator: std.mem.Allocator,
    columns: []const []const u8,
    rows: []const []const []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginArray();
    for (rows) |row| {
        try jw.beginObject();
        for (columns, 0..) |col, idx| {
            try jw.objectField(col);
            const cell = if (idx < row.len) row[idx] else "";
            try jw.write(cell);
        }
        try jw.endObject();
    }
    try jw.endArray();
    return out.toOwnedSlice();
}

// --- Tests ---

const testing = std.testing;

test "serializeTableRowsJson encodes rows as JSON objects and pads short rows" {
    const a = testing.allocator;
    const cols = [_][]const u8{ "namespace", "name", "status" };
    const r0 = [_][]const u8{ "prod", "api-1", "Running" };
    const r1 = [_][]const u8{ "dev", "worker \"a\"" };
    const rows = [_][]const []const u8{ &r0, &r1 };

    const json = try serializeTableRowsJson(a, &cols, &rows);
    defer a.free(json);

    try testing.expectEqualStrings(
        "[{\"namespace\":\"prod\",\"name\":\"api-1\",\"status\":\"Running\"},{\"namespace\":\"dev\",\"name\":\"worker \\\"a\\\"\",\"status\":\"\"}]",
        json,
    );
}

test "DuckDbService reports DuckDbNotFound when binary is absent" {
    const a = testing.allocator;
    var svc = DuckDbService{
        .allocator = a,
        .cli = .{ .allocator = a, .io = runtime.io(), .binary = null },
    };
    defer svc.deinit();

    try testing.expect(!svc.available());
    try testing.expectError(Error.DuckDbNotFound, svc.query("SELECT 1", .{}));
}

test "DuckDbService queryTableRows drives stub binary end to end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    var svc = DuckDbService{
        .allocator = a,
        .cli = .{ .allocator = a, .io = runtime.io(), .binary = null },
    };
    defer svc.deinit();

    const dir = try svc.cli.ensureWorkspace();
    const stub_path = try std.fmt.allocPrint(a, "{s}/duckdb-stub", .{dir});
    defer a.free(stub_path);
    try std.Io.Dir.cwd().writeFile(runtime.io(), .{
        .sub_path = stub_path,
        .data =
        \\#!/bin/sh
        \\printf 'format=%s\nsql=' "$4"
        \\cat "$6"
        \\printf '\n'
        \\exit 0
        \\
        ,
        .flags = .{ .permissions = @fromBackingInt(@intCast(0o700)) },
    });
    svc.cli.binary = try a.dupe(u8, stub_path);

    const cols = [_][]const u8{ "namespace", "name" };
    const r0 = [_][]const u8{ "prod", "gateway-1" };
    const rows = [_][]const []const u8{&r0};

    var res = try svc.queryTableRows(
        &cols,
        &rows,
        "SELECT namespace, count(*) FROM snapshot GROUP BY 1",
        .{ .format = .markdown },
    );
    defer res.deinit(a);
    try testing.expect(res.ok);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "format=-markdown") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "CREATE TEMP VIEW snapshot") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "SELECT namespace, count(*) FROM snapshot GROUP BY 1") != null);
}
