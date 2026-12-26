//! Data-only partitioned JSONL projector for PostgreSQL `COPY ... FROM stdin` streams.
const std = @import("std");
const parser = @import("parser.zig");

pub const default_part_limit_bytes: usize = 16 * 1024 * 1024;
pub const default_file_mode: u32 = 0o600;

pub const DisallowedTablePolicy = enum {
    /// Fail immediately when a `COPY` block targets a disallowed schema or table.
    reject,
    /// Skip all rows of disallowed `COPY` blocks until their `\.` terminator.
    skip,
};

pub const ProjectOptions = struct {
    /// Table names permitted for projection.
    allowed_tables: []const []const u8,
    /// Root output directory where projected files are written.
    output_dir: []const u8,
    /// Subdirectory within `output_dir` for part files (e.g. `"data"` -> `data/<table>.part-0001.ndjson`).
    /// Pass `""` to write part files directly inside `output_dir`.
    data_subdir: []const u8 = "data",
    /// Maximum byte size per JSONL part file. A single encoded row larger than this returns `error.SourceRowTooLarge`.
    part_limit_bytes: usize = default_part_limit_bytes,
    /// POSIX file mode used when creating output part files (default `0o600`).
    file_mode: u32 = default_file_mode,
    /// Required SQL schema for projected `COPY` blocks. Set to `null` to accept any schema (including unqualified).
    schema: ?[]const u8 = "public",
    /// Behavior when encountering a `COPY` block outside `schema` or `allowed_tables`.
    disallowed_tables: DisallowedTablePolicy = .reject,
    /// Require every table in `allowed_tables` to appear in the stream.
    require_all_allowed_tables: bool = true,
    /// Column names whose non-null decoded text values are parsed as JSON and embedded as structured JSON values.
    json_columns: []const []const u8 = &.{},
};

pub const PartFile = struct {
    table: []const u8,
    relative_path: []const u8,
    sha256: [64]u8,
    bytes: u64,
    rows: u64,
};

pub const TableCount = struct {
    table: []const u8,
    rows: u64,
};

pub const Projection = struct {
    files: []PartFile,
    table_counts: []TableCount,

    pub fn deinit(self: *Projection, allocator: std.mem.Allocator) void {
        for (self.files) |file| {
            allocator.free(file.table);
            allocator.free(file.relative_path);
        }
        allocator.free(self.files);
        for (self.table_counts) |tc| {
            allocator.free(tc.table);
        }
        allocator.free(self.table_counts);
        self.* = undefined;
    }

    pub fn totalRows(self: *const Projection) u64 {
        var total: u64 = 0;
        for (self.table_counts) |tc| total += tc.rows;
        return total;
    }

    pub fn rowCount(self: *const Projection, table: []const u8) ?u64 {
        for (self.table_counts) |tc| {
            if (std.mem.eql(u8, tc.table, table)) return tc.rows;
        }
        return null;
    }
};

pub const ProjectError = parser.StreamError ||
    std.Io.Dir.CreateDirPathError ||
    std.Io.File.OpenError ||
    std.Io.File.Writer.Error ||
    error{
        InvalidPartLimit,
        InvalidOutputSubdir,
        DuplicateAllowedTable,
        UnsafeTableName,
        DisallowedSchema,
        DisallowedTable,
        DuplicateTable,
        MissingAllowedTables,
        SourceRowTooLarge,
        InvalidJsonColumn,
    };

fn filePermissions(mode: u32) std.Io.File.Permissions {
    return if (@hasDecl(std.Io.File.Permissions, "fromMode"))
        .fromMode(@intCast(mode))
    else
        .default_file;
}

fn isSafeName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |b| {
        if (b == '/' or b == '\\' or b == 0) return false;
    }
    return true;
}

fn isSafeSubdir(subdir: []const u8) bool {
    if (subdir.len == 0) return true;
    if (subdir[0] == '/' or subdir[subdir.len - 1] == '/') return false;
    for (subdir) |b| {
        if (b == '\\' or b == 0) return false;
    }
    var components = std.mem.splitScalar(u8, subdir, '/');
    while (components.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

fn isListed(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

const ActivePart = struct {
    file: std.Io.File,
    hasher: std.crypto.hash.sha2.Sha256,
    relative_path: []u8,
    bytes: u64 = 0,
    rows: u64 = 0,

    fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        output_dir: []const u8,
        data_subdir: []const u8,
        table: []const u8,
        part_num: usize,
        mode: u32,
    ) !ActivePart {
        const relative_path = if (data_subdir.len > 0)
            try std.fmt.allocPrint(allocator, "{s}/{s}.part-{d:0>4}.ndjson", .{ data_subdir, table, part_num })
        else
            try std.fmt.allocPrint(allocator, "{s}.part-{d:0>4}.ndjson", .{ table, part_num });
        errdefer allocator.free(relative_path);

        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ output_dir, relative_path });
        defer allocator.free(full_path);

        const file = try std.Io.Dir.cwd().createFile(io, full_path, .{
            .exclusive = true,
            .permissions = filePermissions(mode),
        });

        return .{
            .file = file,
            .hasher = std.crypto.hash.sha2.Sha256.init(.{}),
            .relative_path = relative_path,
        };
    }

    fn writeRow(self: *ActivePart, io: std.Io, encoded: []const u8) !void {
        try self.file.writeStreamingAll(io, encoded);
        self.hasher.update(encoded);
        self.bytes += encoded.len;
        self.rows += 1;
    }

    fn finish(self: *ActivePart, allocator: std.mem.Allocator, io: std.Io, table: []const u8) !PartFile {
        const owned_table = try allocator.dupe(u8, table);
        errdefer allocator.free(owned_table);
        self.file.close(io);
        const rel = self.relative_path;
        const result: PartFile = .{
            .table = owned_table,
            .relative_path = rel,
            .sha256 = std.fmt.bytesToHex(self.hasher.finalResult(), .lower),
            .bytes = self.bytes,
            .rows = self.rows,
        };
        self.* = undefined;
        return result;
    }

    fn abort(self: *ActivePart, allocator: std.mem.Allocator, io: std.Io) void {
        self.file.close(io);
        allocator.free(self.relative_path);
        self.* = undefined;
    }
};

/// Stream a PostgreSQL `COPY ... FROM stdin` dump into partitioned JSONL files under `options.output_dir`.
/// Non-COPY SQL statements are ignored and never executed.
/// Returns structured `Projection` metadata containing per-part file digests/sizes/row counts and
/// per-table totals; the caller owns the returned `Projection` and must call `deinit(allocator)`.
pub fn project(
    allocator: std.mem.Allocator,
    io: std.Io,
    reader: *std.Io.Reader,
    options: ProjectOptions,
) ProjectError!Projection {
    if (options.part_limit_bytes == 0) return error.InvalidPartLimit;
    if (!isSafeSubdir(options.data_subdir)) return error.InvalidOutputSubdir;

    for (options.allowed_tables, 0..) |table, idx| {
        if (!isSafeName(table)) return error.UnsafeTableName;
        for (options.allowed_tables[0..idx]) |prior| {
            if (std.mem.eql(u8, prior, table)) return error.DuplicateAllowedTable;
        }
    }

    const part_dir = if (options.data_subdir.len > 0)
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ options.output_dir, options.data_subdir })
    else
        try allocator.dupe(u8, options.output_dir);
    defer allocator.free(part_dir);
    try std.Io.Dir.cwd().createDirPath(io, part_dir);

    var files: std.ArrayList(PartFile) = .empty;
    errdefer {
        for (files.items) |f| {
            allocator.free(f.table);
            allocator.free(f.relative_path);
        }
        files.deinit(allocator);
    }

    var table_counts: std.ArrayList(TableCount) = .empty;
    errdefer {
        for (table_counts.items) |tc| allocator.free(tc.table);
        table_counts.deinit(allocator);
    }

    var seen_tables: std.StringHashMapUnmanaged(usize) = .empty;
    defer seen_tables.deinit(allocator);

    var active: ?ActivePart = null;
    errdefer if (active) |*part| part.abort(allocator, io);

    var current_table_idx: usize = 0;
    var current_part_num: usize = 0;

    var row_buf: std.Io.Writer.Allocating = .init(allocator);
    defer row_buf.deinit();

    var json_arena: std.heap.ArenaAllocator = .init(allocator);
    defer json_arena.deinit();

    var stream = parser.Stream.init(allocator, reader);
    defer stream.deinit();

    while (try stream.next()) |event| {
        switch (event) {
            .table_start => |header| {
                const schema_ok = if (options.schema) |expected_schema|
                    header.schema != null and std.mem.eql(u8, header.schema.?, expected_schema)
                else
                    true;
                const table_allowed = isListed(options.allowed_tables, header.table);

                if (!schema_ok or !table_allowed) {
                    switch (options.disallowed_tables) {
                        .reject => return if (!schema_ok) error.DisallowedSchema else error.DisallowedTable,
                        .skip => {
                            try stream.skipTable();
                            continue;
                        },
                    }
                }

                if (seen_tables.contains(header.table)) return error.DuplicateTable;

                try table_counts.ensureUnusedCapacity(allocator, 1);
                try seen_tables.ensureUnusedCapacity(allocator, 1);
                const owned_name = try allocator.dupe(u8, header.table);
                const idx = table_counts.items.len;
                table_counts.appendAssumeCapacity(.{ .table = owned_name, .rows = 0 });
                seen_tables.putAssumeCapacity(owned_name, idx);

                current_table_idx = idx;
                current_part_num = 1;
                active = try ActivePart.open(
                    allocator,
                    io,
                    options.output_dir,
                    options.data_subdir,
                    owned_name,
                    current_part_num,
                    options.file_mode,
                );
            },
            .row => |row| {
                row_buf.shrinkRetainingCapacity(0);
                _ = json_arena.reset(.retain_capacity);

                var jw: std.json.Stringify = .{ .writer = &row_buf.writer };
                jw.beginObject() catch return error.OutOfMemory;
                for (row.columns, row.values) |column, maybe_value| {
                    jw.objectField(column) catch return error.OutOfMemory;
                    if (maybe_value) |val| {
                        if (isListed(options.json_columns, column)) {
                            const parsed = std.json.parseFromSliceLeaky(std.json.Value, json_arena.allocator(), val, .{}) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => return error.InvalidJsonColumn,
                            };
                            jw.write(parsed) catch return error.OutOfMemory;
                        } else {
                            jw.write(val) catch return error.OutOfMemory;
                        }
                    } else {
                        jw.write(null) catch return error.OutOfMemory;
                    }
                }
                jw.endObject() catch return error.OutOfMemory;
                row_buf.writer.writeByte('\n') catch return error.OutOfMemory;

                const encoded = row_buf.written();
                if (encoded.len > options.part_limit_bytes) return error.SourceRowTooLarge;

                const table_name = table_counts.items[current_table_idx].table;
                if (active.?.bytes + encoded.len > options.part_limit_bytes) {
                    try files.ensureUnusedCapacity(allocator, 1);
                    const finished = try active.?.finish(allocator, io, table_name);
                    active = null;
                    files.appendAssumeCapacity(finished);

                    current_part_num += 1;
                    active = try ActivePart.open(
                        allocator,
                        io,
                        options.output_dir,
                        options.data_subdir,
                        table_name,
                        current_part_num,
                        options.file_mode,
                    );
                }

                try active.?.writeRow(io, encoded);
                table_counts.items[current_table_idx].rows += 1;
            },
            .table_end => {
                if (active) |*part| {
                    try files.ensureUnusedCapacity(allocator, 1);
                    const table_name = table_counts.items[current_table_idx].table;
                    const finished = try part.finish(allocator, io, table_name);
                    active = null;
                    files.appendAssumeCapacity(finished);
                }
            },
        }
    }

    if (options.require_all_allowed_tables and seen_tables.count() != options.allowed_tables.len) {
        return error.MissingAllowedTables;
    }

    const owned_files = try files.toOwnedSlice(allocator);
    errdefer {
        for (owned_files) |f| {
            allocator.free(f.table);
            allocator.free(f.relative_path);
        }
        allocator.free(owned_files);
    }

    const owned_counts = try table_counts.toOwnedSlice(allocator);
    return .{
        .files = owned_files,
        .table_counts = owned_counts,
    };
}
