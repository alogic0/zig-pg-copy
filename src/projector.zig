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

/// Per-table projection rule controlling schema matching, logical output naming,
/// presence requirements, column allowlisting, and JSON column decoding.
pub const TableRule = struct {
    /// Table name appearing in the PostgreSQL `COPY` header.
    source_table: []const u8,
    /// Logical table name used for output filenames (`data/<output_table>.part-0001.ndjson`),
    /// `PartFile.table`, `TableCount.table`, and duplicate-table tracking. Defaults to `source_table`.
    output_table: ?[]const u8 = null,
    /// Optional per-table SQL schema match. Falls back to `ProjectOptions.schema` or
    /// `StreamOptions.schema` when `null`.
    schema: ?[]const u8 = null,
    /// Whether this table must appear before `finish()` succeeds.
    required: bool = true,
    /// Optional column allowlist. When non-null, only listed columns are decoded and written;
    /// excluded columns are not decoded or allocated.
    allowed_columns: ?[]const []const u8 = null,
    /// When true, fail with `error.MissingProjectedFields` if a row has 0 emitted fields
    /// after `allowed_columns` filtering.
    require_non_empty_row: bool = false,
    /// Optional per-table JSON column override. Falls back to `ProjectOptions.json_columns`
    /// or stream/projector `json_columns` when `null`.
    json_columns: ?[]const []const u8 = null,

    pub fn effectiveOutputTable(self: TableRule) []const u8 {
        return self.output_table orelse self.source_table;
    }
};

/// Optional per-row transform/redaction callback invoked after field population
/// (and `require_non_empty_row` check) and before JSON serialization and part sizing.
/// Allocations made with `allocator` are backed by a per-row arena and reclaimed after the row is written.
pub const RowTransformFn = *const fn (
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    output_table: []const u8,
    row: *std.json.ObjectMap,
) anyerror!void;

pub const ProjectorConfig = struct {
    /// Root output directory where projected files are written.
    output_dir: []const u8,
    /// Subdirectory within `output_dir` for part files (e.g. `"data"` -> `data/<table>.part-0001.ndjson`).
    /// Pass `""` to write part files directly inside `output_dir`.
    data_subdir: []const u8 = "data",
    /// Maximum byte size per JSONL part file. A single encoded row larger than this returns `error.SourceRowTooLarge`.
    part_limit_bytes: usize = default_part_limit_bytes,
    /// POSIX file mode used when creating output part files (default `0o600`).
    file_mode: u32 = default_file_mode,
    /// Default column names whose non-null decoded text values are parsed as JSON and embedded as
    /// structured JSON values. Can be overridden per stream or per `TableRule`.
    json_columns: []const []const u8 = &.{},
    /// Optional per-row transform/redaction callback applied across projected streams.
    on_row: ?RowTransformFn = null,
    /// Opaque context pointer passed to `on_row`.
    on_row_ctx: ?*anyopaque = null,
};

pub const StreamOptions = struct {
    /// Table names permitted for projection in this stream (shorthand for `TableRule` entries
    /// with all columns allowed and `required = require_all_allowed_tables`).
    allowed_tables: []const []const u8 = &.{},
    /// Per-table projection rules for this stream.
    table_rules: []const TableRule = &.{},
    /// Default SQL schema for projected `COPY` blocks in this stream. Individual `TableRule.schema`
    /// values override this when non-null. Set to `null` to accept any schema (including unqualified).
    schema: ?[]const u8 = "public",
    /// Behavior when encountering a `COPY` block not matched by `allowed_tables` or `table_rules`.
    disallowed_tables: DisallowedTablePolicy = .reject,
    /// Require every table in `allowed_tables` to be seen before `finish()` succeeds.
    /// Does not override per-rule `TableRule.required`.
    require_all_allowed_tables: bool = true,
    /// Optional stream-level JSON column override. When `null`, inherits `ProjectorConfig.json_columns`.
    /// Individual `TableRule.json_columns` values take precedence over this.
    json_columns: ?[]const []const u8 = null,
    /// Optional stream-level `on_row` override. When `null`, inherits `ProjectorConfig.on_row`.
    on_row: ?RowTransformFn = null,
    /// Opaque context pointer passed to `StreamOptions.on_row` when it is non-null.
    on_row_ctx: ?*anyopaque = null,
};

pub const ProjectOptions = struct {
    /// Table names permitted for projection (shorthand for `TableRule` entries
    /// with all columns allowed and `required = require_all_allowed_tables`).
    allowed_tables: []const []const u8 = &.{},
    /// Per-table projection rules (column allowlists, optional/required tables,
    /// output table renaming, per-table schemas, and per-table JSON columns).
    table_rules: []const TableRule = &.{},
    /// Root output directory where projected files are written.
    output_dir: []const u8,
    /// Subdirectory within `output_dir` for part files (e.g. `"data"` -> `data/<table>.part-0001.ndjson`).
    /// Pass `""` to write part files directly inside `output_dir`.
    data_subdir: []const u8 = "data",
    /// Maximum byte size per JSONL part file. A single encoded row larger than this returns `error.SourceRowTooLarge`.
    part_limit_bytes: usize = default_part_limit_bytes,
    /// POSIX file mode used when creating output part files (default `0o600`).
    file_mode: u32 = default_file_mode,
    /// Default required SQL schema for projected `COPY` blocks. Individual `TableRule.schema`
    /// values override this when non-null. Set to `null` to accept any schema (including unqualified).
    schema: ?[]const u8 = "public",
    /// Behavior when encountering a `COPY` block not matched by `allowed_tables` or `table_rules`.
    disallowed_tables: DisallowedTablePolicy = .reject,
    /// Require every table in `allowed_tables` to appear in the stream.
    /// Does not override per-rule `TableRule.required`.
    require_all_allowed_tables: bool = true,
    /// Default column names whose non-null decoded text values are parsed as JSON and embedded as
    /// structured JSON values. Individual `TableRule.json_columns` values override this when non-null.
    json_columns: []const []const u8 = &.{},
    /// Optional per-row transform/redaction callback invoked after field population
    /// (and `require_non_empty_row` check) and before JSON serialization and part sizing.
    on_row: ?RowTransformFn = null,
    /// Opaque context pointer passed to `on_row`.
    on_row_ctx: ?*anyopaque = null,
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
        MissingProjectedFields,
        SourceRowTooLarge,
        InvalidJsonColumn,
        ProjectorAlreadyFinished,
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

fn eqlOptionalSlice(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn schemaMatches(expected_schema: ?[]const u8, actual_schema: ?[]const u8) bool {
    if (expected_schema) |expected| {
        return actual_schema != null and std.mem.eql(u8, actual_schema.?, expected);
    }
    return true;
}

fn dupeStringSlice(allocator: std.mem.Allocator, items: []const []const u8) error{OutOfMemory}![][]u8 {
    const out = try allocator.alloc([]u8, items.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (items, 0..) |item, i| {
        out[i] = try allocator.dupe(u8, item);
        initialized = i + 1;
    }
    return out;
}

fn freeStringSlice(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |s| allocator.free(s);
    allocator.free(items);
}

const ResolvedRule = struct {
    source_table: []const u8,
    output_table: []const u8,
    schema: ?[]const u8,
    required: bool,
    allowed_columns: ?[]const []const u8,
    require_non_empty_row: bool,
    json_columns: []const []const u8,
};

fn resolveStreamRules(
    allocator: std.mem.Allocator,
    stream_options: StreamOptions,
    default_json_columns: []const []const u8,
) error{ OutOfMemory, UnsafeTableName, DuplicateAllowedTable }![]ResolvedRule {
    const total = stream_options.allowed_tables.len + stream_options.table_rules.len;
    const rules = try allocator.alloc(ResolvedRule, total);
    errdefer allocator.free(rules);

    const stream_json_columns = stream_options.json_columns orelse default_json_columns;
    var count: usize = 0;

    for (stream_options.allowed_tables) |table| {
        if (!isSafeName(table)) return error.UnsafeTableName;
        rules[count] = .{
            .source_table = table,
            .output_table = table,
            .schema = stream_options.schema,
            .required = stream_options.require_all_allowed_tables,
            .allowed_columns = null,
            .require_non_empty_row = false,
            .json_columns = stream_json_columns,
        };
        count += 1;
    }

    for (stream_options.table_rules) |rule| {
        const output_table = rule.effectiveOutputTable();
        if (rule.source_table.len == 0 or !isSafeName(output_table)) return error.UnsafeTableName;
        rules[count] = .{
            .source_table = rule.source_table,
            .output_table = output_table,
            .schema = rule.schema orelse stream_options.schema,
            .required = rule.required,
            .allowed_columns = rule.allowed_columns,
            .require_non_empty_row = rule.require_non_empty_row,
            .json_columns = rule.json_columns orelse stream_json_columns,
        };
        count += 1;
    }

    for (rules, 0..) |rule, idx| {
        for (rules[0..idx]) |prior| {
            if (std.mem.eql(u8, prior.output_table, rule.output_table)) {
                return error.DuplicateAllowedTable;
            }
            if (std.mem.eql(u8, prior.source_table, rule.source_table) and
                eqlOptionalSlice(prior.schema, rule.schema))
            {
                return error.DuplicateAllowedTable;
            }
        }
    }

    return rules;
}

fn matchRule(
    rules: []const ResolvedRule,
    header_schema: ?[]const u8,
    header_table: []const u8,
) ?*const ResolvedRule {
    var wildcard_match: ?*const ResolvedRule = null;
    for (rules) |*rule| {
        if (!std.mem.eql(u8, rule.source_table, header_table)) continue;
        if (rule.schema) |expected_schema| {
            if (header_schema != null and std.mem.eql(u8, header_schema.?, expected_schema)) {
                return rule;
            }
        } else if (wildcard_match == null) {
            wildcard_match = rule;
        }
    }
    return wildcard_match;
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

/// Incremental multi-stream partitioned JSONL projector.
/// Allows projecting multiple PostgreSQL `COPY ... FROM stdin` streams sequentially into a
/// single combined `Projection` with shared duplicate-table detection, SHA-256 part metadata,
/// row counts, and required-table validation on `finish()`.
pub const Projector = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    output_dir: []u8,
    data_subdir: []u8,
    part_limit_bytes: usize,
    file_mode: u32,
    json_columns: [][]u8,
    on_row: ?RowTransformFn,
    on_row_ctx: ?*anyopaque,
    files: std.ArrayList(PartFile) = .empty,
    table_counts: std.ArrayList(TableCount) = .empty,
    seen_tables: std.StringHashMapUnmanaged(void) = .empty,
    required_tables: std.StringHashMapUnmanaged(void) = .empty,
    row_buf: std.Io.Writer.Allocating,
    json_arena: std.heap.ArenaAllocator,
    finished: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: ProjectorConfig,
    ) ProjectError!Projector {
        if (config.part_limit_bytes == 0) return error.InvalidPartLimit;
        if (!isSafeSubdir(config.data_subdir)) return error.InvalidOutputSubdir;

        const owned_output_dir = try allocator.dupe(u8, config.output_dir);
        errdefer allocator.free(owned_output_dir);

        const owned_data_subdir = try allocator.dupe(u8, config.data_subdir);
        errdefer allocator.free(owned_data_subdir);

        const owned_json_columns = try dupeStringSlice(allocator, config.json_columns);
        errdefer freeStringSlice(allocator, owned_json_columns);

        const part_dir = if (owned_data_subdir.len > 0)
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ owned_output_dir, owned_data_subdir })
        else
            try allocator.dupe(u8, owned_output_dir);
        defer allocator.free(part_dir);
        try std.Io.Dir.cwd().createDirPath(io, part_dir);

        return .{
            .allocator = allocator,
            .io = io,
            .output_dir = owned_output_dir,
            .data_subdir = owned_data_subdir,
            .part_limit_bytes = config.part_limit_bytes,
            .file_mode = config.file_mode,
            .json_columns = owned_json_columns,
            .on_row = config.on_row,
            .on_row_ctx = config.on_row_ctx,
            .row_buf = .init(allocator),
            .json_arena = .init(allocator),
        };
    }

    pub fn deinit(self: *Projector) void {
        for (self.files.items) |f| {
            self.allocator.free(f.table);
            self.allocator.free(f.relative_path);
        }
        self.files.deinit(self.allocator);

        for (self.table_counts.items) |tc| {
            self.allocator.free(tc.table);
        }
        self.table_counts.deinit(self.allocator);

        var seen_it = self.seen_tables.keyIterator();
        while (seen_it.next()) |key| self.allocator.free(key.*);
        self.seen_tables.deinit(self.allocator);

        var req_it = self.required_tables.keyIterator();
        while (req_it.next()) |key| self.allocator.free(key.*);
        self.required_tables.deinit(self.allocator);

        self.row_buf.deinit();
        self.json_arena.deinit();
        freeStringSlice(self.allocator, self.json_columns);
        self.allocator.free(self.data_subdir);
        self.allocator.free(self.output_dir);
        self.* = undefined;
    }

    /// Return whether a table with logical name `output_table` has already been seen across
    /// projected streams.
    pub fn hasTable(self: *const Projector, output_table: []const u8) bool {
        return self.seen_tables.contains(output_table);
    }

    /// Project all matching `COPY` blocks from `reader` according to `stream_options`.
    /// May be called multiple times before `finish()`. Non-COPY SQL statements are ignored.
    pub fn projectStream(
        self: *Projector,
        reader: *std.Io.Reader,
        stream_options: StreamOptions,
    ) anyerror!void {
        if (self.finished) return error.ProjectorAlreadyFinished;

        const rules = try resolveStreamRules(self.allocator, stream_options, self.json_columns);
        defer self.allocator.free(rules);

        for (rules) |rule| {
            if (rule.required and !self.required_tables.contains(rule.output_table)) {
                const owned = try self.allocator.dupe(u8, rule.output_table);
                errdefer self.allocator.free(owned);
                try self.required_tables.put(self.allocator, owned, {});
            }
        }

        const effective_on_row = stream_options.on_row orelse self.on_row;
        const effective_on_row_ctx = if (stream_options.on_row != null)
            stream_options.on_row_ctx
        else
            self.on_row_ctx;

        var active: ?ActivePart = null;
        errdefer if (active) |*part| part.abort(self.allocator, self.io);

        var active_rule: ?*const ResolvedRule = null;
        var current_table_idx: usize = 0;
        var current_part_num: usize = 0;

        var stream = parser.Stream.init(self.allocator, reader);
        defer stream.deinit();

        while (try stream.next()) |event| {
            switch (event) {
                .table_start => |header| {
                    const matched = matchRule(rules, header.schema, header.table) orelse {
                        switch (stream_options.disallowed_tables) {
                            .reject => {
                                var any_schema_ok = false;
                                var any_table_ok = false;
                                for (rules) |rule| {
                                    if (schemaMatches(rule.schema, header.schema)) any_schema_ok = true;
                                    if (std.mem.eql(u8, rule.source_table, header.table)) any_table_ok = true;
                                }
                                if (rules.len == 0) {
                                    any_schema_ok = schemaMatches(stream_options.schema, header.schema);
                                }
                                if (!any_schema_ok or any_table_ok) return error.DisallowedSchema;
                                return error.DisallowedTable;
                            },
                            .skip => {
                                try stream.skipTable();
                                continue;
                            },
                        }
                    };

                    if (self.seen_tables.contains(matched.output_table)) {
                        return error.DuplicateTable;
                    }

                    if (matched.allowed_columns) |allowed_columns| {
                        try stream.selectColumns(allowed_columns);
                    }

                    try self.table_counts.ensureUnusedCapacity(self.allocator, 1);
                    try self.seen_tables.ensureUnusedCapacity(self.allocator, 1);

                    const owned_count_name = try self.allocator.dupe(u8, matched.output_table);
                    errdefer self.allocator.free(owned_count_name);
                    const owned_seen_name = try self.allocator.dupe(u8, matched.output_table);
                    errdefer self.allocator.free(owned_seen_name);

                    active = try ActivePart.open(
                        self.allocator,
                        self.io,
                        self.output_dir,
                        self.data_subdir,
                        matched.output_table,
                        1,
                        self.file_mode,
                    );

                    const idx = self.table_counts.items.len;
                    self.table_counts.appendAssumeCapacity(.{ .table = owned_count_name, .rows = 0 });
                    self.seen_tables.putAssumeCapacity(owned_seen_name, {});

                    active_rule = matched;
                    current_table_idx = idx;
                    current_part_num = 1;
                },
                .row => |row| {
                    const rule = active_rule.?;
                    if (rule.require_non_empty_row and row.columns.len == 0) {
                        return error.MissingProjectedFields;
                    }

                    self.row_buf.shrinkRetainingCapacity(0);
                    _ = self.json_arena.reset(.retain_capacity);
                    const row_alloc = self.json_arena.allocator();
                    const table_name = self.table_counts.items[current_table_idx].table;

                    if (effective_on_row) |transform_fn| {
                        var row_map: std.json.ObjectMap = .empty;
                        try row_map.ensureTotalCapacity(row_alloc, row.columns.len);
                        for (row.columns, row.values) |column, maybe_value| {
                            const val: std.json.Value = if (maybe_value) |raw_val| blk: {
                                if (isListed(rule.json_columns, column)) {
                                    break :blk std.json.parseFromSliceLeaky(
                                        std.json.Value,
                                        row_alloc,
                                        raw_val,
                                        .{},
                                    ) catch |err| switch (err) {
                                        error.OutOfMemory => return error.OutOfMemory,
                                        else => return error.InvalidJsonColumn,
                                    };
                                }
                                break :blk .{ .string = raw_val };
                            } else .null;
                            row_map.putAssumeCapacity(column, val);
                        }

                        try transform_fn(effective_on_row_ctx, row_alloc, table_name, &row_map);

                        var jw: std.json.Stringify = .{ .writer = &self.row_buf.writer };
                        jw.write(std.json.Value{ .object = row_map }) catch return error.OutOfMemory;
                        self.row_buf.writer.writeByte('\n') catch return error.OutOfMemory;
                    } else {
                        var jw: std.json.Stringify = .{ .writer = &self.row_buf.writer };
                        jw.beginObject() catch return error.OutOfMemory;
                        for (row.columns, row.values) |column, maybe_value| {
                            jw.objectField(column) catch return error.OutOfMemory;
                            if (maybe_value) |raw_val| {
                                if (isListed(rule.json_columns, column)) {
                                    const parsed = std.json.parseFromSliceLeaky(
                                        std.json.Value,
                                        row_alloc,
                                        raw_val,
                                        .{},
                                    ) catch |err| switch (err) {
                                        error.OutOfMemory => return error.OutOfMemory,
                                        else => return error.InvalidJsonColumn,
                                    };
                                    jw.write(parsed) catch return error.OutOfMemory;
                                } else {
                                    jw.write(raw_val) catch return error.OutOfMemory;
                                }
                            } else {
                                jw.write(null) catch return error.OutOfMemory;
                            }
                        }
                        jw.endObject() catch return error.OutOfMemory;
                        self.row_buf.writer.writeByte('\n') catch return error.OutOfMemory;
                    }

                    const encoded = self.row_buf.written();
                    if (encoded.len > self.part_limit_bytes) return error.SourceRowTooLarge;

                    if (active.?.bytes + encoded.len > self.part_limit_bytes) {
                        try self.files.ensureUnusedCapacity(self.allocator, 1);
                        const finished_part = try active.?.finish(self.allocator, self.io, table_name);
                        active = null;
                        self.files.appendAssumeCapacity(finished_part);

                        current_part_num += 1;
                        active = try ActivePart.open(
                            self.allocator,
                            self.io,
                            self.output_dir,
                            self.data_subdir,
                            table_name,
                            current_part_num,
                            self.file_mode,
                        );
                    }

                    try active.?.writeRow(self.io, encoded);
                    self.table_counts.items[current_table_idx].rows += 1;
                },
                .table_end => {
                    if (active) |*part| {
                        try self.files.ensureUnusedCapacity(self.allocator, 1);
                        const table_name = self.table_counts.items[current_table_idx].table;
                        const finished_part = try part.finish(self.allocator, self.io, table_name);
                        active = null;
                        self.files.appendAssumeCapacity(finished_part);
                    }
                    active_rule = null;
                },
            }
        }
    }

    /// Validate that every required table registered across projected streams was seen,
    /// and transfer ownership of the accumulated `Projection` metadata to the caller.
    /// The caller must still call `deinit()` on this `Projector` and `deinit(allocator)`
    /// on the returned `Projection`.
    pub fn finish(self: *Projector) ProjectError!Projection {
        if (self.finished) return error.ProjectorAlreadyFinished;

        var req_it = self.required_tables.keyIterator();
        while (req_it.next()) |req_key| {
            if (!self.seen_tables.contains(req_key.*)) {
                return error.MissingAllowedTables;
            }
        }

        const owned_files = try self.files.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_files) |f| {
                self.allocator.free(f.table);
                self.allocator.free(f.relative_path);
            }
            self.allocator.free(owned_files);
        }

        const owned_counts = try self.table_counts.toOwnedSlice(self.allocator);
        self.finished = true;
        return .{
            .files = owned_files,
            .table_counts = owned_counts,
        };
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
) anyerror!Projection {
    if (options.part_limit_bytes == 0) return error.InvalidPartLimit;
    if (!isSafeSubdir(options.data_subdir)) return error.InvalidOutputSubdir;

    const stream_options: StreamOptions = .{
        .allowed_tables = options.allowed_tables,
        .table_rules = options.table_rules,
        .schema = options.schema,
        .disallowed_tables = options.disallowed_tables,
        .require_all_allowed_tables = options.require_all_allowed_tables,
    };

    // Validate table rules before creating output directories.
    {
        const validated = try resolveStreamRules(allocator, stream_options, options.json_columns);
        allocator.free(validated);
    }

    var projector = try Projector.init(allocator, io, .{
        .output_dir = options.output_dir,
        .data_subdir = options.data_subdir,
        .part_limit_bytes = options.part_limit_bytes,
        .file_mode = options.file_mode,
        .json_columns = options.json_columns,
        .on_row = options.on_row,
        .on_row_ctx = options.on_row_ctx,
    });
    defer projector.deinit();

    try projector.projectStream(reader, stream_options);
    return projector.finish();
}
