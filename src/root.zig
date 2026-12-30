//! Compile Effect-style SQL fragments without a database connection.
//! All input slices are borrowed through compile(). Prepared owns the result.
const std = @import("std");
const Text = []const u8;
const Allocator = std.mem.Allocator;

pub const Dialect = enum { sqlite, pg };

/// Pass each entry to the driver in order. Bytes remain distinct from UTF-8.
pub const Value = union(enum) {
    null,
    integer: i64,
    real: f64,
    boolean: bool,
    text: Text,
    blob: Text,
};

pub const Row = []const Value;
pub const Insert = struct { columns: []const Text, rows: []const Row };
pub const Update = struct { columns: []const Text, values: Row };

pub const Fragment = union(enum) {
    /// Use lit() for the constant parts of a query.
    literal: *const fn () Text,
    identifier: Text,
    bind: Value,
    sequence: []const Fragment,
    csv: []const Fragment,
    all: []const Fragment,
    /// Effect or([]) is true. Guard empty allow-lists before choosing this.
    effect_or: []const Fragment,
    /// sql.in(column, values) renders 1=0 for an empty list.
    where_in: struct { column: Text, values: Row },
    /// Include the operator. The caller supplies the left operand and space.
    in_list: Row,
    not_in_list: Row,
    /// The table or SET keyword belongs in the preceding fragment.
    insert: Insert,
    update: Update,
};

/// Interpolated data belongs in bind, never in the template itself.
pub fn lit(comptime source: Text) Fragment {
    @setEvalBranchQuota(2000 + 20 * source.len);
    if (comptime !validText(source)) @compileError("expected UTF-8 SQL without NUL");
    return .{ .literal = &struct {
        fn get() Text {
            return source;
        }
    }.get };
}

pub const Prepared = struct {
    sql: Text,
    params: Row,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Prepared) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const max_parameters = 4096;
pub const max_bytes = 1024 * 1024;
pub const max_depth = 32;
pub const max_fragments = 16384;
pub const max_columns = 256;

pub const Error = error{
    OutOfMemory,
    InvalidIdentifier,
    InvalidText,
    NonFinite,
    InvalidShape,
    DuplicateColumn,
    TooManyParameters,
    TooLarge,
    TooDeep,
    TooManyFragments,
};

/// Compile into a fresh arena. A failed call discards all partial output.
pub fn compile(allocator: Allocator, dialect: Dialect, parts: []const Fragment) Error!Prepared {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var c: Compiler = .{ .a = arena.allocator(), .dialect = dialect };
    try c.join(parts, "", 0);
    return .{ .sql = c.sql.items, .params = c.params.items, .arena = arena };
}

fn validText(s: Text) bool {
    return std.mem.findScalar(u8, s, 0) == null and std.unicode.utf8ValidateSlice(s);
}

const Compiler = struct {
    a: Allocator,
    dialect: Dialect,
    sql: std.ArrayList(u8) = .empty,
    params: std.ArrayList(Value) = .empty,
    remaining: usize = max_bytes,
    fragments: usize = 0,

    fn account(self: *Compiler, len: usize) Error!void {
        if (len > self.remaining) return error.TooLarge;
        self.remaining -= len;
    }

    fn write(self: *Compiler, s: Text) Error!void {
        try self.account(s.len);
        try self.sql.appendSlice(self.a, s);
    }

    fn validateIdentifier(self: *Compiler, name: Text) Error!void {
        if (name.len > self.remaining) return error.TooLarge;
        if (name.len == 0 or name[0] == '.' or name[name.len - 1] == '.' or
            std.mem.find(u8, name, "..") != null or !validText(name)) return error.InvalidIdentifier;
    }

    fn identifier(self: *Compiler, name: Text) Error!void {
        try self.validateIdentifier(name);
        var components = std.mem.splitScalar(u8, name, '.');
        var first = true;
        while (components.next()) |part| {
            if (!first) try self.write(".");
            first = false;
            try self.write("\"");
            var start: usize = 0;
            for (part, 0..) |ch, i| {
                if (ch != '"') continue;
                try self.write(part[start..i]);
                try self.write("\"\"");
                start = i + 1;
            }
            try self.write(part[start..]);
            try self.write("\"");
        }
    }

    fn bind(self: *Compiler, value: Value) Error!void {
        if (self.params.items.len == max_parameters) return error.TooManyParameters;
        var owned = value;
        switch (value) {
            .text, .blob => |data| {
                try self.account(data.len);
                if (value == .text and !validText(data)) return error.InvalidText;
                const copy = try self.a.dupe(u8, data);
                owned = if (value == .text) .{ .text = copy } else .{ .blob = copy };
            },
            .real => |number| if (!std.math.isFinite(number)) return error.NonFinite,
            else => {},
        }
        try self.params.append(self.a, owned);
        switch (self.dialect) {
            .sqlite => try self.write("?"),
            .pg => {
                var buf: [24]u8 = undefined;
                const token = std.fmt.bufPrint(&buf, "${d}", .{self.params.items.len}) catch unreachable;
                try self.write(token);
            },
        }
    }

    fn tuple(self: *Compiler, values: Row) Error!void {
        try self.write("(");
        for (values, 0..) |v, i| {
            if (i != 0) try self.write(",");
            try self.bind(v);
        }
        try self.write(")");
    }

    fn membership(self: *Compiler, values: Row, negative: bool) Error!void {
        if (values.len == 0 and self.dialect == .pg) {
            return self.write(if (negative) "<> ALL('{}')" else "= ANY('{}')");
        }
        try self.write(if (negative) "NOT IN " else "IN ");
        if (values.len == 0) return self.write("(SELECT NULL WHERE 1=0)");
        try self.tuple(values);
    }

    fn columns(self: *Compiler, names: []const Text, assignments: ?Row) Error!void {
        if (names.len == 0 or names.len > max_columns) return error.InvalidShape;
        if (assignments) |row| {
            if (row.len != names.len) return error.InvalidShape;
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.a);
        for (names, 0..) |name, i| {
            if (i != 0) try self.write(if (assignments == null) "," else ", ");
            try self.identifier(name);
            const key = if (self.dialect == .sqlite) try std.ascii.allocLowerString(self.a, name) else name;
            if ((try seen.getOrPut(self.a, key)).found_existing) return error.DuplicateColumn;
            if (assignments) |row| {
                try self.write(" = ");
                try self.bind(row[i]);
            }
        }
    }

    fn insertRows(self: *Compiler, input: Insert) Error!void {
        if (input.rows.len == 0) return error.InvalidShape;
        try self.write("(");
        try self.columns(input.columns, null);
        try self.write(") VALUES ");
        for (input.rows, 0..) |row, i| {
            if (row.len != input.columns.len) return error.InvalidShape;
            if (i != 0) try self.write(",");
            try self.tuple(row);
        }
    }

    fn group(self: *Compiler, parts: []const Fragment, sep: Text, depth: usize) Error!void {
        if (parts.len == 0) return self.write("1=1");
        if (parts.len > 1) try self.write("(");
        try self.join(parts, sep, depth);
        if (parts.len > 1) try self.write(")");
    }

    fn join(self: *Compiler, parts: []const Fragment, sep: Text, depth: usize) Error!void {
        if (depth > max_depth) return error.TooDeep;
        if (parts.len > max_fragments - self.fragments) return error.TooManyFragments;
        self.fragments += parts.len;
        for (parts, 0..) |part, i| {
            if (i != 0) try self.write(sep);
            switch (part) {
                .literal => |get| try self.write(get()),
                .identifier => |name| try self.identifier(name),
                .bind => |v| try self.bind(v),
                .sequence => |xs| try self.join(xs, "", depth + 1),
                .csv => |xs| try self.join(xs, ",", depth + 1),
                .all => |xs| try self.group(xs, " AND ", depth + 1),
                .effect_or => |xs| try self.group(xs, " OR ", depth + 1),
                .where_in => |condition| {
                    if (condition.values.len == 0) {
                        try self.validateIdentifier(condition.column);
                        try self.account(condition.column.len);
                        try self.write("1=0");
                    } else {
                        try self.identifier(condition.column);
                        try self.write(" IN ");
                        try self.tuple(condition.values);
                    }
                },
                .in_list => |xs| try self.membership(xs, false),
                .not_in_list => |xs| try self.membership(xs, true),
                .insert => |input| try self.insertRows(input),
                .update => |input| try self.columns(input.columns, input.values),
            }
        }
    }
};

test {
    _ = @import("tests.zig");
}
