# zig-pg-copy

Zero-dependency Zig 0.17.1 library for safely parsing PostgreSQL `COPY ... FROM stdin` text-format streams and projecting data into partitioned JSONL (NDJSON) files.

Non-`COPY` SQL statements and comments outside `COPY` blocks are ignored and **never executed**.

## Features

- **SQL identifier parsing (`parseIdentifier`)**: validates unquoted lowercase/underscore identifiers (`[a-z_][a-z0-9_]*`) and double-quoted identifiers (`"..."` with `""` unescaping).
- **COPY text-format decoding (`decodeCopyValue`)**: decodes `\N` as `null`, octal escapes (`\000`), hex escapes (`\xNN`), standard escapes (`\b`, `\f`, `\n`, `\r`, `\t`, `\v`, `\\`), and enforces valid UTF-8.
- **COPY header parsing (`parseCopyHeader`)**: parses `COPY [schema.]table (col1, ...) FROM stdin;` headers with quoted names and duplicate-column rejection.
- **Streaming parser (`Stream` & `forEachRow`)**: pull-based event iterator (`table_start`, `row`, `table_end`) with `skipTable()` support and a push-based `forEachRow` callback helper.
- **Partitioned JSONL projector (`project`)**: streams allowed tables into ordered, size-bounded part files (`0o600` by default, exclusive creation), optionally decodes designated JSON columns as structured JSON values, and returns `Projection` metadata with SHA-256 digests, byte sizes, and row counts.

## Usage

```zig
const std = @import("std");
const pg_copy = @import("pg_copy");

pub fn example(allocator: std.mem.Allocator, io: std.Io, reader: *std.Io.Reader) !void {
    var projection = try pg_copy.project(allocator, io, reader, .{
        .allowed_tables = &.{ "profiles", "payments" },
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

## Build & Test

```sh
zig fmt --check build.zig build.zig.zon src
zig build test -j2
zig build test -Doptimize=ReleaseSafe -j2
```

## License

MIT — see [LICENSE](LICENSE).
