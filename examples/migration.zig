const std = @import("std");
const sql = @import("effect_sql_statement");

pub fn main(init: std.process.Init) !void {
    const rows = [_]sql.Row{&.{ .{ .integer = 1 }, .{ .text = "first migration" } }};
    var stmt = try sql.compile(init.gpa, .pg, &.{
        sql.lit("INSERT INTO "),
        .{ .identifier = "migrations" },
        sql.lit(" "),
        .{ .insert = .{ .columns = &.{ "migration_id", "name" }, .rows = &rows } },
    });
    defer stmt.deinit();
    const out = std.Io.File.stdout();
    try out.writeStreamingAll(init.io, stmt.sql);
    // Only display the known sample data. A driver receives stmt.params in order.
    var buf: [80]u8 = undefined;
    const sample = try std.fmt.bufPrint(&buf, "\n{d} | {s}\n", .{ stmt.params[0].integer, stmt.params[1].text });
    try out.writeStreamingAll(init.io, sample);
}
