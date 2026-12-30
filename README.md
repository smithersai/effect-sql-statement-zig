# Effect SQL statements for Zig

Build PostgreSQL and SQLite statements with ordered, typed parameters. This library covers the template and record helpers used by Smithers migrations, retention filters and related Effect 4.1.1 code. Keep your existing driver for execution and transactions.

## Try one insert

Use Zig 0.17.1 on Linux x86-64. The library and [example](examples/migration.zig) need only Zig. From the root of a clean checkout run

```sh
zig version
zig build run
zig build test
```

The [example](examples/migration.zig) prints the PostgreSQL statement and the two sample bindings on separate lines.

```text
INSERT INTO "migrations" ("migration_id","name") VALUES ($1,$2)
1 | first migration
```

Switch `.pg` to `.sqlite` in the example and run again. You should see `VALUES (?,?)` with the same data. Try giving both columns the name `name`. The example should stop with `DuplicateColumn`. Restore the two distinct names and the original dialect to recover.

## Use it from another project

With a checkout in `effect-sql-statement-zig`, run the following from its parent directory. This uses an explicit module mapping and keeps the consumer outside the package.

```sh
cp effect-sql-statement-zig/examples/migration.zig demo.zig
zig run --dep effect_sql_statement -Mroot=demo.zig -Meffect_sql_statement=effect-sql-statement-zig/src/root.zig
```

For a project using Zig's package manager, pin your reviewed revision from a clean checkout. Run the following in a separate Zig project next to that checkout. Commit the resulting manifest including the content hash.

```sh
rev=$(git -C ../effect-sql-statement-zig rev-parse HEAD)
zig fetch --save=effect_sql_statement "https://github.com/smithersai/effect-sql-statement-zig/archive/$rev.tar.gz"
```

In `build.zig`, after creating your executable `exe`, import the module with the same target and optimization settings.

```zig
const dep = b.dependency("effect_sql_statement", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("effect_sql_statement", dep.module("effect_sql_statement"));
```

Use `const sql = @import("effect_sql_statement");` in your program. If a fresh build cannot resolve the module, check that the dependency, exported module and import all use the spelling shown above. A hash mismatch requires checking the archive and revision before updating the pin.

## Build a filter

Inside a fallible function taking `allocator: std.mem.Allocator`, use a fragment for each distinct part of the query.

```zig
const ids = [_]sql.Value{ .{ .integer = 2 }, .{ .integer = 5 } };
var query = try sql.compile(allocator, .pg, &.{
    sql.lit("SELECT id FROM items r WHERE "),
    .{ .all = &.{
        .{ .where_in = .{ .column = "r.id", .values = &ids } },
        .{ .sequence = &.{ sql.lit("r.kind = "), .{ .bind = .{ .text = "open" } } } },
    } },
});
defer query.deinit();
```

This produces `SELECT id FROM items r WHERE ("r"."id" IN ($1,$2) AND r.kind = $3)` with the values `2`, `5` and `open`, in that order.

Pass `query.sql` and `query.params` together to the driver. Map the tagged values to the driver's null, signed integer, real, boolean, text and binary types. Keep the result alive until the driver has consumed both. Release it exactly once. Compilation copies all text and binary data into a fresh arena, so inputs can be discarded after the call. Keep nested slices alive through the call. Returning a fragment pointing into a helper's stack frame leaves a dangling slice.

## Porting rules

| Effect operation | Zig fragment | Behavior |
| --- | --- | --- |
| Template string part | `sql.lit("...")` | Trusted constant SQL. Supply no manual placeholders. |
| Interpolated data | `.bind` | One parameter per occurrence, including repeated fragments. |
| `sql(name)` | `.identifier` | Double embedded quotes and quote each dot-separated part. Choose allowed table and column names in the caller. |
| Adjacent fragments or `sql.csv` | `.sequence`, `.csv` | Join with an empty string or a comma. Supply any prefix separately. |
| `sql.and`, `sql.or` | `.all`, `.effect_or` | One clause stays bare. Multiple clauses get one surrounding pair of parentheses. |
| `sql.in(column, values)` | `.where_in` | Includes the column and operator. An empty list renders `1=0`. |
| `id IN` or `id NOT IN` followed by `sql.in(values)` | `sql.lit("id ")` then `.in_list` or `.not_in_list` | The fragment owns the operator and handles an empty list in the selected dialect. |
| `sql.insert(records)` | `.insert` | Supply ordered columns and equally wide rows. Prefix with the table and a space. |
| `sql.update(record, omit)` | `.update` | Supply just the retained columns and values after `SET`. Append conditions and any `RETURNING` clause separately. |

**Empty groups require care.** Effect 4.1.1 emits `1=1` for both empty AND and empty OR. When an empty set must match nothing, use `.where_in` or handle the empty case explicitly. Use nested groups to express precedence. The compiler never adds parentheses around each individual raw clause.

For an empty suffix list, SQLite uses `IN (SELECT NULL WHERE 1=0)` or its negation. PostgreSQL uses `= ANY('{}')` or `<> ALL('{}')`. This differs from the column helper even for a nullable left operand.

### Limits and errors

- The compiler rejects empty identifier parts, invalid UTF-8, NUL in text, non-finite numbers, empty or ragged records and duplicate columns. For SQLite it folds ASCII case when checking duplicates. Use a blob for arbitrary bytes and explicit `.null` for missing values.
- A statement allows 4,096 parameters, 256 write columns, 32 levels of nesting and 16,384 fragments. The 1 MiB budget counts rendered SQL, copied text and blobs, and column names validated for empty membership filters. Driver limits can be lower. Split a batch or simplify the query when a limit is reached.
- The [error set](src/root.zig) distinguishes invalid shapes, identifiers and values from allocation and size limits. A failed compilation frees its arena.
- The API targets the default naming behavior and `.withoutTransform`. Apply any case conversion and JavaScript object key ordering before building the input. Dynamic raw SQL, arbitrary helper plugins, record expressions, multi-row updates, schema migrations, connections, streaming and cancellation stay with the caller.

## Verify the comparison

```sh
zig fmt --check build.zig build.zig.zon src examples tests
zig build test -Doptimize=ReleaseSafe
bash tests/compare.sh
```

The [comparison](tests/compare.mjs) additionally requires Bash, npm and Node 24.22.2 or 26.15.1. It installs the [locked reference](tests/package-lock.json) in a temporary directory, checks 8,192 SQL and parameter pairs against Effect and executes 3,072 SQLite statements in memory. Expected rows are calculated separately from the SQL.

To execute 3,072 PostgreSQL statements too, install the PostgreSQL server tools, put `initdb` and `pg_ctl` on your PATH and run `bash tests/compare.sh --postgres` as an ordinary user. The script starts a disposable cluster on a private Unix socket with TCP disabled and rolls back the fixture transaction. It needs no existing database or credentials.

This is the first release. See the [change log](CHANGELOG.md) for scope and [license](LICENSE) for notices.
