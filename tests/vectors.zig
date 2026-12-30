//! Deterministic input families shared with the independent Effect oracle.
const std = @import("std");
const sql = @import("effect_sql_statement");
const F = sql.Fragment;
const V = sql.Value;
const lit = sql.lit;

pub fn main(init: std.process.Init) !void {
    const out = std.Io.File.stdout();
    var buffer: [8192]u8 = undefined;
    var writer = out.writer(init.io, &buffer);
    const stream = &writer.interface;
    for ([_]sql.Dialect{ .sqlite, .pg }) |dialect| {
        for (0..512) |index| {
            const id: V = .{ .integer = @intCast(index) };
            const names = [_][]const u8{ "first", "a\"b", "café 🍵", "x' ) --", "?", "a.b", "name", "" };
            const name: V = .{ .text = names[(index / 5) % names.len] };
            const table = ([_][]const u8{ "migrations", "db.migrations", "new\"table", "更新" })[(index / 7) % 4];
            const row = [_]V{ id, name };
            const other = [_]V{ .{ .integer = -1 }, .null };
            const ids = [_]V{ id, .{ .integer = 0 }, .{ .integer = 2 }, .{ .integer = 3 } };
            const selected = ids[0 .. index % 5];
            const member: F = .{ .where_in = .{ .column = "r.id", .values = selected } };
            const kinds: F = .{ .sequence = &.{ lit("r.kind = "), .{ .bind = name } } };
            const alternatives = [_]F{ member, kinds, lit("r.kind IS NULL") };
            const group: F = .{ .effect_or = alternatives[0 .. (index / 4) % 4] };
            const filters = [_]F{ group, lit("r.id >= 2"), lit("r.id <> 4") };
            const columns = [_][]const u8{ "migration_id", "name" };
            const batch = [_]sql.Row{ &row, &other };

            try emit(stream, init.gpa, dialect, &.{ lit("SELECT id FROM items r WHERE "), member, lit(" ORDER BY id") });
            try emit(stream, init.gpa, dialect, &.{ lit("SELECT id FROM items WHERE id "), .{ .not_in_list = selected }, lit(" ORDER BY id") });
            try emit(stream, init.gpa, dialect, &.{ lit("SELECT id FROM items WHERE id "), .{ .in_list = selected }, lit(" ORDER BY id") });
            try emit(stream, init.gpa, dialect, &.{ lit("SELECT id FROM items r WHERE "), .{ .all = filters[0 .. index % 4] }, lit(" ORDER BY id") });
            try emit(stream, init.gpa, dialect, &.{ lit("INSERT INTO "), .{ .identifier = table }, lit(" "), .{ .insert = .{ .columns = &columns, .rows = batch[0 .. 1 + index % 2] } }, lit(" RETURNING "), .{ .identifier = "name" } });
            try emit(stream, init.gpa, dialect, &.{ lit("UPDATE migrations SET "), .{ .update = .{ .columns = &.{"name"}, .values = &.{.{ .text = "revised" }} } }, lit(" WHERE migration_id = "), .{ .bind = id }, lit(" RETURNING name") });
            try emit(stream, init.gpa, dialect, &.{ lit("SELECT "), .{ .csv = &.{ .{ .identifier = table }, .{ .bind = id } } }, lit(" WHERE "), group, lit(" OR "), group, lit(" LIMIT "), .{ .bind = id } });
            try emit(stream, init.gpa, dialect, &.{ lit("INSERT INTO "), .{ .identifier = "migrations" }, lit(" "), .{ .insert = .{ .columns = &columns, .rows = &.{&row} } }, lit(" RETURNING name") });
        }
    }
    try stream.flush();
}

fn emit(w: *std.Io.Writer, a: std.mem.Allocator, dialect: sql.Dialect, parts: []const F) !void {
    var q = try sql.compile(a, dialect, parts);
    defer q.deinit();
    try std.json.Stringify.value(.{ q.sql, q.params }, .{}, w);
    try w.writeByte('\n');
}
