const std = @import("std");
const t = std.testing;
const sql = @import("root.zig");
const V = sql.Value;
const F = sql.Fragment;
const text = t.expectEqualStrings;
const lit = sql.lit;
const one: V = .{ .integer = 1 };
const two: V = .{ .integer = 2 };
const sample = [_]V{ one, two };

fn check(dialect: sql.Dialect, parts: []const F, expected: []const u8, params: sql.Row) !void {
    var q = try sql.compile(t.allocator, dialect, parts);
    defer q.deinit();
    try text(expected, q.sql);
    try t.expectEqualDeep(params, q.params);
}

test "reuse the same nested filter in two places and across dialects" {
    const filter: F = .{ .all = &.{
        .{ .where_in = .{ .column = "r.k\"ind", .values = &sample } },
        .{ .effect_or = &.{ lit("thread IS NULL"), .{ .sequence = &.{ lit("thread = "), .{ .bind = .{ .text = "café" } } } } } },
    } };
    const parts = [_]F{ filter, lit(" OR "), filter };
    const row = [_]V{ one, two, .{ .text = "café" } };
    const args = row ++ row;
    const sqlite = "(\"r\".\"k\"\"ind\" IN (?,?) AND (thread IS NULL OR thread = ?))";
    try check(.sqlite, &parts, sqlite ++ " OR " ++ sqlite, &args);
    try check(.pg, &parts, "(\"r\".\"k\"\"ind\" IN ($1,$2) AND (thread IS NULL OR thread = $3)) OR (\"r\".\"k\"\"ind\" IN ($4,$5) AND (thread IS NULL OR thread = $6))", &args);
}

test "empty lists distinguish column membership, list suffixes and groups" {
    const parts = [_]F{
        .{ .effect_or = &.{} },                                    lit(" "),   .{ .all = &.{} },     lit(" "),
        .{ .where_in = .{ .column = "ignored", .values = &.{} } }, lit(" x "), .{ .in_list = &.{} }, lit(" y "),
        .{ .not_in_list = &.{} },
    };
    try check(.pg, &parts, "1=1 1=1 1=0 x = ANY('{}') y <> ALL('{}')", &.{});
    try check(.sqlite, &parts, "1=1 1=1 1=0 x IN (SELECT NULL WHERE 1=0) y NOT IN (SELECT NULL WHERE 1=0)", &.{});
    try check(.pg, &.{.{ .all = &.{lit("q")} }}, "q", &.{});
    try check(.pg, &.{.{ .effect_or = &.{lit("r")} }}, "r", &.{});
    try check(.pg, &.{.{ .csv = &.{} }}, "", &.{});
    try check(.pg, &.{ lit("x "), .{ .not_in_list = &sample } }, "x NOT IN ($1,$2)", &sample);
}

test "migration insert plus returning binds follow all rows" {
    const first = [_]V{ one, .{ .text = "one" } };
    const second = [_]V{ two, .null };
    const parts = [_]F{
        lit("INSERT INTO "),                                                                        .{ .identifier = "main.migrations" }, lit(" "),
        .{ .insert = .{ .columns = &.{ "migration_id", "name" }, .rows = &.{ &first, &second } } }, lit(" RETURNING "),                   .{ .csv = &.{ .{ .identifier = "name" }, .{ .bind = one } } },
    };
    try check(.pg, &parts, "INSERT INTO \"main\".\"migrations\" (\"migration_id\",\"name\") VALUES ($1,$2),($3,$4) RETURNING \"name\",$5", &(first ++ second ++ [_]V{one}));
}

test "update preserves order and signed scalar boundaries" {
    const data = [_]V{ .{ .integer = std.math.minInt(i64) }, .{ .integer = std.math.maxInt(i64) }, .{ .boolean = false }, .{ .real = -1.5 } };
    const update: F = .{ .update = .{ .columns = &.{ "a", "b", "c", "d" }, .values = &data } };
    try check(.sqlite, &.{update}, "\"a\" = ?, \"b\" = ?, \"c\" = ?, \"d\" = ?", &data);
}

test "owned SQL, strings and bytes survive changes to every input" {
    var title = "a\"b".*;
    var note = "');?".*;
    var blob = [_]u8{ 0, 1, 0xff };
    var input = [_]V{ .{ .text = &note }, .{ .blob = &blob } };
    var q = try sql.compile(t.allocator, .pg, &.{ .{ .identifier = &title }, lit(" "), .{ .in_list = &input } });
    defer q.deinit();
    title[0] = 'x';
    note[0] = 'x';
    blob[0] = 4;
    input[0] = .null;
    try text("\"a\"\"b\" IN ($1,$2)", q.sql);
    try text("');?", q.params[0].text);
    try text("\x00\x01\xff", q.params[1].blob);
}

fn reject(err: anyerror, part: F) !void {
    try t.expectError(err, sql.compile(t.allocator, .pg, &.{part}));
}

test "invalid data, identifiers and row shapes never yield partial SQL" {
    for ([_][]const u8{ "", ".key", "a.", "a..b", "a\x00", "\xff" }) |name| {
        try reject(error.InvalidIdentifier, .{ .identifier = name });
    }
    for ([_][]const u8{ "\xff", "a\x00b" }) |value| {
        try reject(error.InvalidText, .{ .bind = .{ .text = value } });
    }
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |number| {
        try reject(error.NonFinite, .{ .bind = .{ .real = number } });
    }
    try reject(error.InvalidShape, .{ .insert = .{ .columns = &.{"a"}, .rows = &.{} } });
    try reject(error.InvalidShape, .{ .insert = .{ .columns = &.{}, .rows = &.{&.{}} } });
    try reject(error.DuplicateColumn, .{ .update = .{ .columns = &.{ "a", "a" }, .values = &sample } });
    try reject(error.InvalidShape, .{ .update = .{ .columns = &.{"a"}, .values = &sample } });
    try reject(error.InvalidShape, .{ .insert = .{ .columns = &.{ "a", "b" }, .rows = &.{ &sample, &.{one} } } });
    const values: [sql.max_columns + 1]V = @splat(one);
    const too_many: [sql.max_columns + 1][]const u8 = @splat("a");
    try reject(error.InvalidShape, .{ .update = .{ .columns = &too_many, .values = &values } });
}

test "parameter limit and numbering across decimal boundaries" {
    const values = try t.allocator.alloc(V, sql.max_parameters + 1);
    defer t.allocator.free(values);
    @memset(values, one);
    var q = try sql.compile(t.allocator, .pg, &.{.{ .in_list = values[0..sql.max_parameters] }});
    defer q.deinit();
    for ([_][]const u8{ "$9,$10,", "$99,$100,", "$999,$1000,", "$4096)" }) |pair| {
        try t.expect(std.mem.find(u8, q.sql, pair) != null);
    }
    try reject(error.TooManyParameters, .{ .in_list = values });
}

test "byte budget is cumulative across SQL and owned values" {
    const bytes = try t.allocator.alloc(u8, sql.max_bytes + 1);
    defer t.allocator.free(bytes);
    @memset(bytes, 'x');
    try reject(error.TooLarge, .{ .identifier = bytes });
    const discarded: F = .{ .where_in = .{ .column = bytes[0 .. sql.max_bytes / 2], .values = &.{} } };
    try reject(error.TooLarge, .{ .sequence = &.{ discarded, discarded } });
    try reject(error.TooLarge, .{ .bind = .{ .blob = bytes } });
    try reject(error.TooLarge, .{ .bind = .{ .text = bytes[0..sql.max_bytes] } });
    try check(.sqlite, &.{.{ .bind = .{ .text = bytes[0 .. sql.max_bytes - 1] } }}, "?", &.{.{ .text = bytes[0 .. sql.max_bytes - 1] }});
}

test "depth and work budgets bound cyclic and wide input" {
    var cycle: [1]F = undefined;
    cycle[0] = .{ .sequence = &cycle };
    try reject(error.TooDeep, cycle[0]);
    cycle[0] = .{ .all = &cycle };
    try reject(error.TooDeep, cycle[0]);
    const wide = try t.allocator.alloc(F, sql.max_fragments);
    defer t.allocator.free(wide);
    @memset(wide, lit(""));
    try check(.pg, wide, "", &.{});
    try reject(error.TooManyFragments, .{ .sequence = wide });
}

fn allocations(a: std.mem.Allocator) !void {
    const row = [_]V{ .{ .blob = "a\x00b" }, .{ .text = "sample" } };
    var q = try sql.compile(a, .pg, &.{.{ .insert = .{ .columns = &.{ "a", "b" }, .rows = &.{ &row, &row } } }});
    defer q.deinit();
    try text("(\"a\",\"b\") VALUES ($1,$2),($3,$4)", q.sql);
}

test "no leaks across every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, allocations, .{});
}

test "invalid column is rejected even with no row values" {
    try reject(error.InvalidIdentifier, .{ .where_in = .{ .column = "a..b", .values = &.{} } });
}

test "SQLite folds only ASCII in write columns while PostgreSQL preserves case" {
    const update: F = .{ .update = .{ .columns = &.{ "a", "A" }, .values = &sample } };
    try t.expectError(error.DuplicateColumn, sql.compile(t.allocator, .sqlite, &.{update}));
    try check(.pg, &.{update}, "\"a\" = $1, \"A\" = $2", &sample);
    try check(.sqlite, &.{.{ .insert = .{ .columns = &.{ "ä", "Ä" }, .rows = &.{&sample} } }}, "(\"ä\",\"Ä\") VALUES (?,?)", &sample);
}

test "a long constant query can be compiled" {
    const spaces: [4096]u8 = @splat(' ');
    const statement = "SELECT" ++ spaces ++ "1";
    try check(.pg, &.{lit(statement)}, statement, &.{});
}

test "only groups with multiple clauses supply parentheses" {
    try check(.pg, &.{.{ .all = &.{ lit("active"), .{ .effect_or = &.{ lit("a"), lit("b") } } } }}, "(active AND (a OR b))", &.{});
}
