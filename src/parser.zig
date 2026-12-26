//! Safe parser for PostgreSQL `COPY ... FROM stdin` text-format streams.
//! Non-COPY SQL statements and comments outside `COPY` blocks are skipped and never executed.
const std = @import("std");

pub const IdentifierError = error{
    InvalidCopyIdentifier,
    OutOfMemory,
};

pub const ValueError = error{
    TruncatedCopyEscape,
    InvalidCopyEscape,
    InvalidCopyUtf8,
    OutOfMemory,
};

pub const HeaderError = IdentifierError || error{
    InvalidCopyHeader,
    InvalidCopyColumns,
    DuplicateCopyColumn,
};

pub const StreamError = HeaderError || ValueError || error{
    ReadFailed,
    StreamTooLong,
    UnterminatedCopyData,
    CopyFieldCountMismatch,
};

pub const CopyHeader = struct {
    schema: ?[]const u8,
    table: []const u8,
    columns: []const []const u8,

    pub fn deinit(self: *CopyHeader, allocator: std.mem.Allocator) void {
        if (self.schema) |s| allocator.free(s);
        allocator.free(self.table);
        for (self.columns) |col| allocator.free(col);
        allocator.free(self.columns);
        self.* = undefined;
    }
};

pub const Row = struct {
    schema: ?[]const u8,
    table: []const u8,
    columns: []const []const u8,
    values: []const ?[]const u8,
};

pub const TableEnd = struct {
    schema: ?[]const u8,
    table: []const u8,
};

pub const Event = union(enum) {
    table_start: *const CopyHeader,
    row: Row,
    table_end: TableEnd,
};

/// Parse a PostgreSQL SQL identifier token (either unquoted lowercase/underscore
/// `[a-z_][a-z0-9_]*` or double-quoted `"..."` with `""` unescaping).
pub fn parseIdentifier(allocator: std.mem.Allocator, raw: []const u8) IdentifierError![]u8 {
    const token = std.mem.trim(u8, raw, " \t");
    if (token.len == 0) return error.InvalidCopyIdentifier;
    if (token[0] == '"') {
        if (token.len < 3 or token[token.len - 1] != '"') return error.InvalidCopyIdentifier;
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var i: usize = 1;
        while (i < token.len - 1) : (i += 1) {
            if (token[i] == '"') {
                i += 1;
                if (i >= token.len - 1 or token[i] != '"') return error.InvalidCopyIdentifier;
            }
            out.writer.writeByte(token[i]) catch return error.OutOfMemory;
        }
        return out.toOwnedSlice();
    }
    if (!(std.ascii.isLower(token[0]) or token[0] == '_')) return error.InvalidCopyIdentifier;
    for (token[1..]) |b| {
        if (!(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '_')) return error.InvalidCopyIdentifier;
    }
    return allocator.dupe(u8, token);
}

/// Decode a single field from a PostgreSQL `COPY` text-format data row.
/// Returns `null` for `\N`. Decodes octal (`\000`), hex (`\xNN`), and
/// standard escapes (`\b`, `\f`, `\n`, `\r`, `\t`, `\v`, `\\`, etc.), then
/// validates that the resulting bytes are valid UTF-8.
pub fn decodeCopyValue(allocator: std.mem.Allocator, raw: []const u8) ValueError!?[]u8 {
    if (std.mem.eql(u8, raw, "\\N")) return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < raw.len) {
        var b = raw[i];
        i += 1;
        if (b == '\\') {
            if (i == raw.len) return error.TruncatedCopyEscape;
            b = raw[i];
            i += 1;
            if (b >= '0' and b <= '7') {
                var value: u16 = b - '0';
                var n: u8 = 1;
                while (i < raw.len and n < 3 and raw[i] >= '0' and raw[i] <= '7') : ({
                    i += 1;
                    n += 1;
                }) {
                    value = value * 8 + (raw[i] - '0');
                }
                if (value > 255) return error.InvalidCopyEscape;
                b = @intCast(value);
            } else if (b == 'x') {
                const start = i;
                var value: u8 = 0;
                while (i < raw.len and i < start + 2 and std.ascii.isHex(raw[i])) : (i += 1) {
                    value = value * 16 + (std.fmt.charToDigit(raw[i], 16) catch unreachable);
                }
                if (i == start) return error.InvalidCopyEscape;
                b = value;
            } else {
                b = switch (b) {
                    'b' => 8,
                    'f' => 12,
                    'n' => 10,
                    'r' => 13,
                    't' => 9,
                    'v' => 11,
                    else => b,
                };
            }
        }
        out.writer.writeByte(b) catch return error.OutOfMemory;
    }
    if (!std.unicode.utf8ValidateSlice(out.written())) return error.InvalidCopyUtf8;
    return try out.toOwnedSlice();
}

const ScannedToken = struct {
    token: []const u8,
    rest: []const u8,
};

fn scanRelationIdentifier(input: []const u8) error{InvalidCopyIdentifier}!ScannedToken {
    if (input.len == 0) return error.InvalidCopyIdentifier;
    if (input[0] == '"') {
        var i: usize = 1;
        while (i < input.len) {
            if (input[i] == '"') {
                if (i + 1 < input.len and input[i + 1] == '"') {
                    i += 2;
                    continue;
                }
                return .{
                    .token = input[0 .. i + 1],
                    .rest = input[i + 1 ..],
                };
            }
            i += 1;
        }
        return error.InvalidCopyIdentifier;
    }
    var i: usize = 0;
    while (i < input.len and input[i] != '.' and input[i] != ' ' and input[i] != '\t' and input[i] != '(') : (i += 1) {}
    if (i == 0) return error.InvalidCopyIdentifier;
    return .{
        .token = input[0..i],
        .rest = input[i..],
    };
}

/// Parse a `COPY [schema.]table (col1, col2, ...) FROM stdin;` header line.
pub fn parseCopyHeader(allocator: std.mem.Allocator, raw_line: []const u8) HeaderError!CopyHeader {
    const line = std.mem.trimEnd(u8, raw_line, "\r\n");
    const prefix = "COPY ";
    const suffix = ") FROM stdin;";
    if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, suffix)) {
        return error.InvalidCopyHeader;
    }
    if (line.len <= prefix.len + suffix.len) return error.InvalidCopyHeader;

    const body = line[prefix.len .. line.len - suffix.len];
    const first = scanRelationIdentifier(body) catch return error.InvalidCopyHeader;
    const first_id = try parseIdentifier(allocator, first.token);

    var schema: ?[]u8 = null;
    var table: []u8 = undefined;
    var rest: []const u8 = undefined;
    errdefer if (schema) |s| allocator.free(s);

    if (first.rest.len > 0 and first.rest[0] == '.') {
        schema = first_id;
        const second = scanRelationIdentifier(first.rest[1..]) catch return error.InvalidCopyHeader;
        table = try parseIdentifier(allocator, second.token);
        rest = second.rest;
    } else {
        table = first_id;
        rest = first.rest;
    }
    errdefer allocator.free(table);

    if (rest.len < 2 or (rest[0] != ' ' and rest[0] != '\t')) return error.InvalidCopyHeader;
    const trimmed_rest = std.mem.trimStart(u8, rest, " \t");
    if (trimmed_rest.len == 0 or trimmed_rest[0] != '(') return error.InvalidCopyHeader;

    const col_list = trimmed_rest[1..];
    var columns: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (columns.items) |col| allocator.free(col);
        columns.deinit(allocator);
    }

    var quoted = false;
    var start: usize = 0;
    for (col_list, 0..) |b, i| {
        if (b == '"') quoted = !quoted;
        if (b == ',' and !quoted) {
            const col = try parseIdentifier(allocator, col_list[start..i]);
            errdefer allocator.free(col);
            for (columns.items) |prior| {
                if (std.mem.eql(u8, prior, col)) return error.DuplicateCopyColumn;
            }
            try columns.append(allocator, col);
            start = i + 1;
        }
    }
    if (quoted) return error.InvalidCopyColumns;

    {
        const last_col = try parseIdentifier(allocator, col_list[start..]);
        errdefer allocator.free(last_col);
        for (columns.items) |prior| {
            if (std.mem.eql(u8, prior, last_col)) return error.DuplicateCopyColumn;
        }
        try columns.append(allocator, last_col);
    }

    return .{
        .schema = schema,
        .table = table,
        .columns = try columns.toOwnedSlice(allocator),
    };
}

/// Pull-based streaming parser over a PostgreSQL `COPY ... FROM stdin` dump.
/// Slices in yielded `Event` values remain valid until the next call to `next()`,
/// `skipTable()`, or `deinit()`.
pub const Stream = struct {
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    current_header: ?CopyHeader = null,
    ended_header: ?CopyHeader = null,
    row_arena: std.heap.ArenaAllocator,
    row_values: std.ArrayList(?[]const u8) = .empty,
    column_mask: std.ArrayList(bool) = .empty,
    selected_columns: std.ArrayList([]const u8) = .empty,
    has_column_filter: bool = false,

    pub fn init(allocator: std.mem.Allocator, reader: *std.Io.Reader) Stream {
        return .{
            .allocator = allocator,
            .reader = reader,
            .row_arena = .init(allocator),
        };
    }

    pub fn deinit(self: *Stream) void {
        if (self.current_header) |*h| h.deinit(self.allocator);
        if (self.ended_header) |*h| h.deinit(self.allocator);
        self.row_values.deinit(self.allocator);
        self.column_mask.deinit(self.allocator);
        self.selected_columns.deinit(self.allocator);
        self.row_arena.deinit();
        self.* = undefined;
    }

    fn clearColumnFilter(self: *Stream) void {
        self.has_column_filter = false;
        self.column_mask.clearRetainingCapacity();
        self.selected_columns.clearRetainingCapacity();
    }

    /// Restrict decoding for the currently active `COPY` table to columns listed in
    /// `allowed_columns`. Excluded columns are not decoded or allocated while row field
    /// counts are still validated against the full `COPY` header.
    /// Call after receiving `.table_start`. Reset automatically on `.table_end` or `skipTable()`.
    pub fn selectColumns(self: *Stream, allowed_columns: []const []const u8) error{OutOfMemory}!void {
        const header = &(self.current_header orelse return);
        self.column_mask.clearRetainingCapacity();
        self.selected_columns.clearRetainingCapacity();
        try self.column_mask.ensureTotalCapacity(self.allocator, header.columns.len);
        try self.selected_columns.ensureTotalCapacity(self.allocator, header.columns.len);
        for (header.columns) |col| {
            var allowed = false;
            for (allowed_columns) |candidate| {
                if (std.mem.eql(u8, col, candidate)) {
                    allowed = true;
                    break;
                }
            }
            self.column_mask.appendAssumeCapacity(allowed);
            if (allowed) {
                self.selected_columns.appendAssumeCapacity(col);
            }
        }
        self.has_column_filter = true;
    }

    /// Advance to the next stream event (`table_start`, `row`, or `table_end`),
    /// or `null` at clean end-of-stream outside any `COPY` block.
    pub fn next(self: *Stream) StreamError!?Event {
        if (self.ended_header) |*h| {
            h.deinit(self.allocator);
            self.ended_header = null;
        }

        if (self.current_header == null) {
            while (try self.reader.takeDelimiter('\n')) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r\n");
                if (!std.mem.startsWith(u8, line, "COPY ")) continue;
                self.clearColumnFilter();
                self.current_header = try parseCopyHeader(self.allocator, line);
                return .{ .table_start = &self.current_header.? };
            }
            return null;
        }

        const header = &self.current_header.?;
        const raw = (try self.reader.takeDelimiter('\n')) orelse return error.UnterminatedCopyData;
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (std.mem.eql(u8, line, "\\.")) {
            self.clearColumnFilter();
            self.ended_header = self.current_header;
            self.current_header = null;
            const ended = &self.ended_header.?;
            return .{ .table_end = .{ .schema = ended.schema, .table = ended.table } };
        }

        _ = self.row_arena.reset(.retain_capacity);
        self.row_values.clearRetainingCapacity();
        const out_columns = if (self.has_column_filter) self.selected_columns.items else header.columns;
        try self.row_values.ensureTotalCapacity(self.allocator, out_columns.len);

        var fields = std.mem.splitScalar(u8, line, '\t');
        for (header.columns, 0..) |_, col_idx| {
            const field = fields.next() orelse return error.CopyFieldCountMismatch;
            if (self.has_column_filter and !self.column_mask.items[col_idx]) continue;
            const decoded = try decodeCopyValue(self.row_arena.allocator(), field);
            self.row_values.appendAssumeCapacity(decoded);
        }
        if (fields.next() != null) return error.CopyFieldCountMismatch;

        return .{ .row = .{
            .schema = header.schema,
            .table = header.table,
            .columns = out_columns,
            .values = self.row_values.items,
        } };
    }

    /// Discard all remaining rows of the currently active `COPY` table until `\.`.
    /// Does not emit a `table_end` event. Returns `error.UnterminatedCopyData` if
    /// EOF is reached before `\.`.
    pub fn skipTable(self: *Stream) error{ ReadFailed, StreamTooLong, UnterminatedCopyData }!void {
        if (self.current_header == null) return;
        while (true) {
            const raw = (try self.reader.takeDelimiter('\n')) orelse return error.UnterminatedCopyData;
            const line = std.mem.trimEnd(u8, raw, "\r\n");
            if (std.mem.eql(u8, line, "\\.")) {
                self.clearColumnFilter();
                self.current_header.?.deinit(self.allocator);
                self.current_header = null;
                return;
            }
        }
    }
};

/// Callback-based convenience wrapper over `Stream` that invokes `onRow(context, row)`
/// for every decoded data row across all `COPY` blocks in `reader`.
pub fn forEachRow(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    context: anytype,
    comptime onRow: fn (@TypeOf(context), Row) anyerror!void,
) anyerror!void {
    var stream = Stream.init(allocator, reader);
    defer stream.deinit();
    while (try stream.next()) |event| {
        switch (event) {
            .row => |row| try onRow(context, row),
            .table_start, .table_end => {},
        }
    }
}
