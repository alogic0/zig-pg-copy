# zig-pg-copy

Zero-dependency Zig 0.17.1 library for safely parsing PostgreSQL `COPY ... FROM stdin` text-format streams and projecting data into partitioned JSONL (NDJSON) files.

Non-`COPY` SQL statements and comments outside `COPY` blocks are ignored and **never executed**.

## Features

- **SQL identifier parsing (`parseIdentifier`)**: validates unquoted lowercase/underscore identifiers (`[a-z_][a-z0-9_]*`) and double-quoted identifiers (`"..."` with `""` unescaping).
- **COPY text-format decoding (`decodeCopyValue`)**: decodes `\N` as `null`, octal escapes (`\000`), hex escapes (`\xNN`), standard escapes (`\b`, `\f`, `\n`, `\r`, `\t`, `\v`, `\\`), and enforces valid UTF-8.
- **COPY header parsing (`parseCopyHeader`)**: parses `COPY [schema.]table (col1, ...) FROM stdin;` headers with quoted names and duplicate-column rejection.
- **Streaming parser (`Stream` & `forEachRow`)**: pull-based event iterator (`table_start`, `row`, `table_end`) with `skipTable()`, zero-decode `selectColumns()` column allowlisting, and a push-based `forEachRow` callback helper.
- **Partitioned JSONL projector (`project` & `Projector`)**: streams allowed tables into ordered, size-bounded part files (`0o600` by default, exclusive creation) with per-table `TableRule` controls (column allowlists that skip decoding excluded columns, required vs optional tables, logical `output_table` renaming, per-table schemas, and per-table JSON column overrides), per-row `on_row` transform/redaction callbacks, incremental multi-stream projection into a single `Projection`, and SHA-256 digests, byte sizes, and row counts.

## Usage

### Basic single-stream projection

```zig
const std = @import("std");
const pg_copy = @import("pg_copy");

pub fn example(allocator: std.mem.Allocator, io: std.Io, reader: *std.Io.Reader) !void {
    var projection = try pg_copy.project(allocator, io, reader, .{
        .allowed_tables = &.{ "accounts", "payments" },
        .output_dir = "/tmp/snapshot-out",
        .part_limit_bytes = 16 * 1024 * 1024,
        .file_mode = 0o600,
        .json_columns = &.{"metadata"},
    });
    defer projection.deinit(allocator);

    for (projection.files) |part| {
        std.debug.print("{s}: {d} rows ({d} bytes, sha256={s})\n", .{
            part.relative_path,
            part.rows,
            part.bytes,
            part.sha256,
        });
    }
}
```

### Per-table rules (`TableRule`) and row redaction (`on_row`)

```zig
const std = @import("std");
const pg_copy = @import("pg_copy");

fn redactAnonymousFilename(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    output_table: []const u8,
    row: *std.json.ObjectMap,
) anyerror!void {
    if (!std.mem.eql(u8, output_table, "uploads")) return;
    const owner = row.get("owner_id") orelse {
        _ = row.orderedRemove("original_filename");
        return;
    };
    const is_empty = owner == .null or (owner == .string and owner.string.len == 0);
    if (is_empty) {
        _ = row.orderedRemove("original_filename");
    }
}

pub fn projectWithRules(allocator: std.mem.Allocator, io: std.Io, reader: *std.Io.Reader) !void {
    var projection = try pg_copy.project(allocator, io, reader, .{
        .output_dir = "/tmp/snapshot-out",
        .json_columns = &.{"metadata"},
        .on_row = redactAnonymousFilename,
        .table_rules = &.{
            .{ .source_table = "accounts", .required = true },
            .{
                .source_table = "uploads",
                .required = false,
                .allowed_columns = &.{ "id", "owner_id", "original_filename", "status" },
                .require_non_empty_row = true,
            },
        },
    });
    defer projection.deinit(allocator);
}
```

### Incremental multi-stream projection (`Projector`)

Use `Projector` to combine multiple `COPY` streams (for example, `public` and `auth` schemas rendered separately) into a single `Projection` with shared duplicate-table detection, SHA-256 part metadata, and required-table validation in `finish()`:

```zig
const std = @import("std");
const pg_copy = @import("pg_copy");

pub fn projectMultiStream(
    allocator: std.mem.Allocator,
    io: std.Io,
    public_reader: *std.Io.Reader,
    auth_reader: *std.Io.Reader,
) !void {
    var projector = try pg_copy.Projector.init(allocator, io, .{
        .output_dir = "/tmp/snapshot-out",
        .json_columns = &.{"metadata"},
    });
    defer projector.deinit();

    try projector.projectStream(public_reader, .{
        .schema = "public",
        .allowed_tables = &.{"accounts"},
        .table_rules = &.{
            .{
                .source_table = "audit_logs",
                .required = false,
                .allowed_columns = &.{ "id", "actor_id", "created_at" },
                .require_non_empty_row = true,
            },
        },
    });

    try projector.projectStream(auth_reader, .{
        .schema = "auth",
        .table_rules = &.{
            .{
                .source_table = "users",
                .output_table = "auth_users",
                .required = true,
                .allowed_columns = &.{ "id", "email", "created_at" },
                .require_non_empty_row = true,
            },
            .{
                .source_table = "identities",
                .output_table = "auth_identities",
                .required = false,
                .allowed_columns = &.{ "user_id", "provider", "provider_id" },
                .require_non_empty_row = true,
            },
        },
    });

    if (projector.hasTable("auth_users")) {
        // Optional inspection before finalization.
    }

    var projection = try projector.finish();
    defer projection.deinit(allocator);
}
```

## Build & Test

```sh
zig fmt --check build.zig build.zig.zon src
zig build test -j2
zig build test -Doptimize=ReleaseSafe -j2
```

## License

MIT — see [LICENSE](LICENSE).
