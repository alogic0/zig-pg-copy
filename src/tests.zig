const std = @import("std");
const pg_copy = @import("pg_copy");

const sample_tables = [_][]const u8{
    "api_keys",
    "billing_ledger",
    "clean_credits_ledger",
    "cleaner_jobs",
    "contact_submissions",
    "minio_files",
    "payments",
    "profiles",
    "promo_code_redemptions",
    "promo_codes",
    "subscriptions",
    "support_tickets",
    "suppressed_emails",
    "ticket_attachments",
    "ticket_replies",
    "user_roles",
};

fn buildAllTablesCopy(
    allocator: std.mem.Allocator,
    profile_rows: []const u8,
    profile_columns: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("-- extra archive SQL is never executed\n");
    for (sample_tables) |table| {
        try out.writer.print("COPY public.{s} ({s}) FROM stdin;\n", .{
            table,
            if (std.mem.eql(u8, table, "profiles")) profile_columns else "id",
        });
        if (std.mem.eql(u8, table, "profiles")) {
            try out.writer.writeAll(profile_rows);
        }
        try out.writer.writeAll("\\.\n");
    }
    return out.toOwnedSlice();
}

fn makeTempDir(allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) ![]u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    return std.fmt.allocPrint(allocator, "/tmp/{s}-{s}", .{ prefix, std.fmt.bytesToHex(random, .lower) });
}

fn sha256File(io: std.Io, path: []const u8) ![64]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

fn replaceAll(
    allocator: std.mem.Allocator,
    input: []const u8,
    needle: []const u8,
    replacement: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var parts = std.mem.splitSequence(u8, input, needle);
    try out.writer.writeAll(parts.first());
    while (parts.next()) |part| {
        try out.writer.writeAll(replacement);
        try out.writer.writeAll(part);
    }
    return out.toOwnedSlice();
}

test "parseIdentifier handles unquoted and double-quoted identifiers" {
    const a = std.testing.allocator;

    const id1 = try pg_copy.parseIdentifier(a, "  profiles_2026\t");
    defer a.free(id1);
    try std.testing.expectEqualStrings("profiles_2026", id1);

    const id2 = try pg_copy.parseIdentifier(a, "_leading_underscore");
    defer a.free(id2);
    try std.testing.expectEqualStrings("_leading_underscore", id2);

    const id3 = try pg_copy.parseIdentifier(a, "\"User \"\"Primary\"\" Key\"");
    defer a.free(id3);
    try std.testing.expectEqualStrings("User \"Primary\" Key", id3);

    const id4 = try pg_copy.parseIdentifier(a, " \"a, b.c\" ");
    defer a.free(id4);
    try std.testing.expectEqualStrings("a, b.c", id4);

    const invalid = [_][]const u8{
        "",
        "   ",
        "1invalid",
        "UpperCase",
        "has-dash",
        "\"\"",
        "\"unterminated",
        "\"unescaped\"quote\"",
        "\"trailing\"junk",
    };
    for (invalid) |raw| {
        try std.testing.expectError(error.InvalidCopyIdentifier, pg_copy.parseIdentifier(a, raw));
    }
}

test "decodeCopyValue handles nulls, escapes, octal, hex, and UTF-8 validation" {
    const a = std.testing.allocator;

    try std.testing.expect((try pg_copy.decodeCopyValue(a, "\\N")) == null);

    const literal_null = (try pg_copy.decodeCopyValue(a, "\\\\N")).?;
    defer a.free(literal_null);
    try std.testing.expectEqualStrings("\\N", literal_null);

    const empty = (try pg_copy.decodeCopyValue(a, "")).?;
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);

    const ctrl = (try pg_copy.decodeCopyValue(a, "line\\nnext\\tvalue\\r\\\\\\b\\f\\v")).?;
    defer a.free(ctrl);
    try std.testing.expectEqualStrings("line\nnext\tvalue\r\\\x08\x0c\x0b", ctrl);

    const octal_utf8 = (try pg_copy.decodeCopyValue(a, "\\303\\251")).?;
    defer a.free(octal_utf8);
    try std.testing.expectEqualStrings("é", octal_utf8);

    const hex_utf8 = (try pg_copy.decodeCopyValue(a, "\\xc3\\xa9")).?;
    defer a.free(hex_utf8);
    try std.testing.expectEqualStrings("é", hex_utf8);

    const single_hex = (try pg_copy.decodeCopyValue(a, "\\x9ok")).?;
    defer a.free(single_hex);
    try std.testing.expectEqualStrings("\tok", single_hex);

    const nul_octal = (try pg_copy.decodeCopyValue(a, "a\\000b")).?;
    defer a.free(nul_octal);
    try std.testing.expectEqualStrings("a\x00b", nul_octal);

    const utf8 = (try pg_copy.decodeCopyValue(a, "日本")).?;
    defer a.free(utf8);
    try std.testing.expectEqualStrings("日本", utf8);

    try std.testing.expectError(error.TruncatedCopyEscape, pg_copy.decodeCopyValue(a, "broken\\"));
    try std.testing.expectError(error.InvalidCopyEscape, pg_copy.decodeCopyValue(a, "\\400"));
    try std.testing.expectError(error.InvalidCopyEscape, pg_copy.decodeCopyValue(a, "\\xzz"));
    try std.testing.expectError(error.InvalidCopyUtf8, pg_copy.decodeCopyValue(a, "\\xff"));
    try std.testing.expectError(error.InvalidCopyUtf8, pg_copy.decodeCopyValue(a, "\\xc3"));
}

test "parseCopyHeader handles schemas, quoted names, columns, and malformed headers" {
    const a = std.testing.allocator;

    var h1 = try pg_copy.parseCopyHeader(a, "COPY public.profiles (id, email, metadata) FROM stdin;\r");
    defer h1.deinit(a);
    try std.testing.expectEqualStrings("public", h1.schema.?);
    try std.testing.expectEqualStrings("profiles", h1.table);
    try std.testing.expectEqual(@as(usize, 3), h1.columns.len);
    try std.testing.expectEqualStrings("id", h1.columns[0]);
    try std.testing.expectEqualStrings("email", h1.columns[1]);
    try std.testing.expectEqualStrings("metadata", h1.columns[2]);

    var h2 = try pg_copy.parseCopyHeader(a, "COPY \"my.schema\".\"my (table)\" (\"id\", \"a, b\", \"c\"\"d\") FROM stdin;");
    defer h2.deinit(a);
    try std.testing.expectEqualStrings("my.schema", h2.schema.?);
    try std.testing.expectEqualStrings("my (table)", h2.table);
    try std.testing.expectEqual(@as(usize, 3), h2.columns.len);
    try std.testing.expectEqualStrings("id", h2.columns[0]);
    try std.testing.expectEqualStrings("a, b", h2.columns[1]);
    try std.testing.expectEqualStrings("c\"d", h2.columns[2]);

    var h3 = try pg_copy.parseCopyHeader(a, "COPY profiles (id) FROM stdin;");
    defer h3.deinit(a);
    try std.testing.expect(h3.schema == null);
    try std.testing.expectEqualStrings("profiles", h3.table);

    try std.testing.expectError(error.DuplicateCopyColumn, pg_copy.parseCopyHeader(a, "COPY public.profiles (id, id) FROM stdin;"));
    try std.testing.expectError(error.InvalidCopyColumns, pg_copy.parseCopyHeader(a, "COPY public.profiles (\"unterminated) FROM stdin;"));
    try std.testing.expectError(error.InvalidCopyHeader, pg_copy.parseCopyHeader(a, "COPY public.profiles FROM stdin;"));
    try std.testing.expectError(error.InvalidCopyHeader, pg_copy.parseCopyHeader(a, "COPY public.profiles (id) FROM '/etc/passwd';"));
    try std.testing.expectError(error.InvalidCopyIdentifier, pg_copy.parseCopyHeader(a, "COPY public.profiles () FROM stdin;"));
}

test "Stream and forEachRow iterate rows and ignore non-COPY SQL" {
    const a = std.testing.allocator;
    const dump =
        "SET statement_timeout = 0;\n" ++
        "DROP TABLE should_never_execute;\n" ++
        "COPY public.alpha (id, note) FROM stdin;\n" ++
        "1\thello\\tworld\n" ++
        "2\t\\N\n" ++
        "\\.\n" ++
        "SELECT dangerous_function();\n" ++
        "COPY public.skip_me (id) FROM stdin;\n" ++
        "bad-skip-row\twith\textra\ttabs\n" ++
        "\\.\n" ++
        "COPY public.beta (\"id\") FROM stdin;\n" ++
        "9\n" ++
        "\\.\n";

    var reader: std.Io.Reader = .fixed(dump);
    var stream = pg_copy.Stream.init(a, &reader);
    defer stream.deinit();

    var seen_rows: usize = 0;
    var ended_tables: usize = 0;
    while (try stream.next()) |event| {
        switch (event) {
            .table_start => |header| {
                if (std.mem.eql(u8, header.table, "skip_me")) {
                    try stream.skipTable();
                }
            },
            .row => |row| {
                seen_rows += 1;
                if (seen_rows == 1) {
                    try std.testing.expectEqualStrings("alpha", row.table);
                    try std.testing.expectEqualStrings("1", row.values[0].?);
                    try std.testing.expectEqualStrings("hello\tworld", row.values[1].?);
                } else if (seen_rows == 2) {
                    try std.testing.expectEqualStrings("2", row.values[0].?);
                    try std.testing.expect(row.values[1] == null);
                } else if (seen_rows == 3) {
                    try std.testing.expectEqualStrings("beta", row.table);
                    try std.testing.expectEqualStrings("9", row.values[0].?);
                }
            },
            .table_end => {
                ended_tables += 1;
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 3), seen_rows);
    try std.testing.expectEqual(@as(usize, 2), ended_tables);

    const callback_dump =
        "COPY public.items (id, name) FROM stdin;\n" ++
        "1\tone\n" ++
        "2\ttwo\n" ++
        "\\.\n";
    var cb_reader: std.Io.Reader = .fixed(callback_dump);
    const Counter = struct {
        rows: usize = 0,
        fn onRow(self: *@This(), row: pg_copy.Row) !void {
            self.rows += 1;
            try std.testing.expectEqualStrings("items", row.table);
            try std.testing.expectEqual(@as(usize, 2), row.values.len);
        }
    };
    var counter: Counter = .{};
    try pg_copy.forEachRow(a, &cb_reader, &counter, Counter.onRow);
    try std.testing.expectEqual(@as(usize, 2), counter.rows);
}

test "project writes JSONL with metadata decoding, digests, permissions, and counts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-basic");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const input = try buildAllTablesCopy(a, "one\t\\N\t{\"note\":\"tab\\\\tvalue\"}\n", "id, email, metadata");
    defer a.free(input);

    var reader: std.Io.Reader = .fixed(input);
    var projection = try pg_copy.project(a, io, &reader, .{
        .allowed_tables = &sample_tables,
        .output_dir = root,
        .part_limit_bytes = 1024,
        .json_columns = &.{"metadata"},
    });
    defer projection.deinit(a);

    try std.testing.expectEqual(@as(usize, sample_tables.len), projection.files.len);
    try std.testing.expectEqual(@as(usize, sample_tables.len), projection.table_counts.len);
    try std.testing.expectEqual(@as(u64, 1), projection.totalRows());
    try std.testing.expectEqual(@as(?u64, 1), projection.rowCount("profiles"));
    try std.testing.expectEqual(@as(?u64, 0), projection.rowCount("payments"));

    const profile_path = try std.fmt.allocPrint(a, "{s}/data/profiles.part-0001.ndjson", .{root});
    defer a.free(profile_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, profile_path, a, .limited(4096));
    defer a.free(content);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, content, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("one", obj.get("id").?.string);
    try std.testing.expect(obj.get("email").? == .null);
    try std.testing.expectEqualStrings("tab\tvalue", obj.get("metadata").?.object.get("note").?.string);

    // Verify digest, byte size, and POSIX permissions for every emitted part file.
    for (projection.files) |part| {
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, part.relative_path });
        defer a.free(full);
        const stat = try std.Io.Dir.cwd().statFile(io, full, .{});
        try std.testing.expectEqual(part.bytes, stat.size);
        const actual_hash = try sha256File(io, full);
        try std.testing.expectEqualStrings(&actual_hash, &part.sha256);
        if (@hasDecl(std.Io.File.Permissions, "toMode")) {
            try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
        }
    }
}

test "project preserves row order across partitioned JSONL files and enforces row size limit" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-parts");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const input = try buildAllTablesCopy(a, "1\ta\t{}\n2\tb\t{}\n", "id, email, metadata");
    defer a.free(input);

    var reader: std.Io.Reader = .fixed(input);
    var projection = try pg_copy.project(a, io, &reader, .{
        .allowed_tables = &sample_tables,
        .output_dir = root,
        .part_limit_bytes = 45,
        .json_columns = &.{"metadata"},
    });
    defer projection.deinit(a);

    try std.testing.expectEqual(@as(usize, sample_tables.len + 1), projection.files.len);
    try std.testing.expectEqual(@as(?u64, 2), projection.rowCount("profiles"));

    const p1_path = try std.fmt.allocPrint(a, "{s}/data/profiles.part-0001.ndjson", .{root});
    defer a.free(p1_path);
    const p2_path = try std.fmt.allocPrint(a, "{s}/data/profiles.part-0002.ndjson", .{root});
    defer a.free(p2_path);

    const p1_bytes = try std.Io.Dir.cwd().readFileAlloc(io, p1_path, a, .limited(4096));
    defer a.free(p1_bytes);
    const p2_bytes = try std.Io.Dir.cwd().readFileAlloc(io, p2_path, a, .limited(4096));
    defer a.free(p2_bytes);

    var parsed1 = try std.json.parseFromSlice(std.json.Value, a, p1_bytes, .{});
    defer parsed1.deinit();
    var parsed2 = try std.json.parseFromSlice(std.json.Value, a, p2_bytes, .{});
    defer parsed2.deinit();

    try std.testing.expectEqualStrings("1", parsed1.value.object.get("id").?.string);
    try std.testing.expectEqualStrings("2", parsed2.value.object.get("id").?.string);

    // Row larger than part_limit_bytes must fail cleanly.
    const small_root = try makeTempDir(a, io, "zig-pg-copy-toolarge");
    defer a.free(small_root);
    defer std.Io.Dir.cwd().deleteTree(io, small_root) catch {};
    var small_reader: std.Io.Reader = .fixed("COPY public.profiles (id) FROM stdin;\n1234567890\n\\.\n");
    try std.testing.expectError(error.SourceRowTooLarge, pg_copy.project(a, io, &small_reader, .{
        .allowed_tables = &.{"profiles"},
        .output_dir = small_root,
        .part_limit_bytes = 10,
    }));
}

test "project rejects missing, duplicate, truncated, and malformed COPY streams" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-malformed");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const empty = try buildAllTablesCopy(a, "", "id,email,metadata");
    defer a.free(empty);

    const duplicate_table = try std.fmt.allocPrint(a, "{s}COPY public.profiles (id) FROM stdin;\n\\.\n", .{empty});
    defer a.free(duplicate_table);

    const mid_unterminated = try replaceAll(
        a,
        empty,
        "COPY public.profiles (id,email,metadata) FROM stdin;\n\\.\n",
        "COPY public.profiles (id,email,metadata) FROM stdin;\n",
    );
    defer a.free(mid_unterminated);

    const truncated_eof = try replaceAll(
        a,
        empty,
        "COPY public.user_roles (id) FROM stdin;\n\\.\n",
        "COPY public.user_roles (id) FROM stdin;\n",
    );
    defer a.free(truncated_eof);

    const short_row = try buildAllTablesCopy(a, "one\n", "id,email,metadata");
    defer a.free(short_row);

    const extra_field = try buildAllTablesCopy(a, "one\ta\t{}\textra\n", "id,email,metadata");
    defer a.free(extra_field);

    const bad_json = try buildAllTablesCopy(a, "one\ta\tnot-json\n", "id,email,metadata");
    defer a.free(bad_json);

    const duplicate_col = try buildAllTablesCopy(a, "one\ta\t{}\n", "id,id,metadata");
    defer a.free(duplicate_col);

    const unknown_table = try replaceAll(a, empty, "COPY public.profiles", "COPY public.unknown");
    defer a.free(unknown_table);

    const wrong_schema = try replaceAll(a, empty, "COPY public.profiles", "COPY auth.profiles");
    defer a.free(wrong_schema);

    const Case = struct {
        input: []const u8,
        expected: pg_copy.ProjectError,
    };
    const cases = [_]Case{
        .{ .input = "", .expected = error.MissingAllowedTables },
        .{ .input = duplicate_table, .expected = error.DuplicateTable },
        .{ .input = mid_unterminated, .expected = error.CopyFieldCountMismatch },
        .{ .input = truncated_eof, .expected = error.UnterminatedCopyData },
        .{ .input = short_row, .expected = error.CopyFieldCountMismatch },
        .{ .input = extra_field, .expected = error.CopyFieldCountMismatch },
        .{ .input = bad_json, .expected = error.InvalidJsonColumn },
        .{ .input = duplicate_col, .expected = error.DuplicateCopyColumn },
        .{ .input = unknown_table, .expected = error.DisallowedTable },
        .{ .input = wrong_schema, .expected = error.DisallowedSchema },
    };

    for (cases, 0..) |tc, idx| {
        const sub = try std.fmt.allocPrint(a, "{s}/case-{d}", .{ root, idx });
        defer a.free(sub);
        var reader: std.Io.Reader = .fixed(tc.input);
        try std.testing.expectError(tc.expected, pg_copy.project(a, io, &reader, .{
            .allowed_tables = &sample_tables,
            .output_dir = sub,
            .part_limit_bytes = 1024,
            .json_columns = &.{"metadata"},
        }));
    }
}

test "project ignores non-COPY SQL, handles quoted columns, and supports skipping disallowed tables" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-skip");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const quoted_base = try buildAllTablesCopy(a, "one\t{}\n", "\"id\", \"metadata\"");
    defer a.free(quoted_base);
    const with_sql = try std.fmt.allocPrint(a, "{s}SELECT dangerous_function();\n", .{quoted_base});
    defer a.free(with_sql);

    const quoted_dir = try std.fmt.allocPrint(a, "{s}/quoted", .{root});
    defer a.free(quoted_dir);
    {
        var reader: std.Io.Reader = .fixed(with_sql);
        var proj = try pg_copy.project(a, io, &reader, .{
            .allowed_tables = &sample_tables,
            .output_dir = quoted_dir,
            .part_limit_bytes = 1024,
            .json_columns = &.{"metadata"},
        });
        defer proj.deinit(a);
        try std.testing.expectEqual(@as(?u64, 1), proj.rowCount("profiles"));
    }

    // Disallowed tables and schemas skipped cleanly when policy is `.skip`.
    const mixed =
        "COPY auth.users (id, secret) FROM stdin;\n" ++
        "u1\ttopsecret\n" ++
        "\\.\n" ++
        "COPY public.profiles (\"id\", \"email\") FROM stdin;\n" ++
        "p1\ta@example.test\n" ++
        "\\.\n" ++
        "COPY public.unlisted (id) FROM stdin;\n" ++
        "x1\n" ++
        "\\.\n";
    const skip_dir = try std.fmt.allocPrint(a, "{s}/skip", .{root});
    defer a.free(skip_dir);
    {
        var reader: std.Io.Reader = .fixed(mixed);
        var proj = try pg_copy.project(a, io, &reader, .{
            .allowed_tables = &.{ "profiles", "payments" },
            .output_dir = skip_dir,
            .data_subdir = "",
            .part_limit_bytes = 1024,
            .disallowed_tables = .skip,
            .require_all_allowed_tables = false,
        });
        defer proj.deinit(a);

        try std.testing.expectEqual(@as(usize, 1), proj.files.len);
        try std.testing.expectEqualStrings("profiles.part-0001.ndjson", proj.files[0].relative_path);
        try std.testing.expectEqual(@as(u64, 1), proj.totalRows());
        try std.testing.expectEqual(@as(?u64, 1), proj.rowCount("profiles"));
        try std.testing.expect(proj.rowCount("unlisted") == null);
        try std.testing.expect(proj.rowCount("users") == null);
    }

    // Unterminated skipped table still errors with UnterminatedCopyData.
    const bad_skip_dir = try std.fmt.allocPrint(a, "{s}/bad-skip", .{root});
    defer a.free(bad_skip_dir);
    var bad_reader: std.Io.Reader = .fixed("COPY public.unlisted (id) FROM stdin;\n1\n");
    try std.testing.expectError(error.UnterminatedCopyData, pg_copy.project(a, io, &bad_reader, .{
        .allowed_tables = &.{"profiles"},
        .output_dir = bad_skip_dir,
        .disallowed_tables = .skip,
        .require_all_allowed_tables = false,
    }));
}

test "project validates options and refuses unsafe table names or clobbering" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-opts");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var r1: std.Io.Reader = .fixed("");
    try std.testing.expectError(error.InvalidPartLimit, pg_copy.project(a, io, &r1, .{
        .allowed_tables = &.{"profiles"},
        .output_dir = root,
        .part_limit_bytes = 0,
    }));

    var r2: std.Io.Reader = .fixed("");
    try std.testing.expectError(error.UnsafeTableName, pg_copy.project(a, io, &r2, .{
        .allowed_tables = &.{"../escape"},
        .output_dir = root,
    }));

    var r3: std.Io.Reader = .fixed("");
    try std.testing.expectError(error.DuplicateAllowedTable, pg_copy.project(a, io, &r3, .{
        .allowed_tables = &.{ "profiles", "profiles" },
        .output_dir = root,
    }));

    var r4: std.Io.Reader = .fixed("");
    try std.testing.expectError(error.InvalidOutputSubdir, pg_copy.project(a, io, &r4, .{
        .allowed_tables = &.{"profiles"},
        .output_dir = root,
        .data_subdir = "../outside",
    }));

    // Exclusive file creation prevents clobbering existing output files.
    const dump = "COPY public.profiles (id) FROM stdin;\n1\n\\.\n";
    var r5: std.Io.Reader = .fixed(dump);
    var first = try pg_copy.project(a, io, &r5, .{
        .allowed_tables = &.{"profiles"},
        .output_dir = root,
    });
    defer first.deinit(a);

    var r6: std.Io.Reader = .fixed(dump);
    try std.testing.expectError(error.PathAlreadyExists, pg_copy.project(a, io, &r6, .{
        .allowed_tables = &.{"profiles"},
        .output_dir = root,
    }));
}

test "Stream.selectColumns skips decoding excluded columns while enforcing field counts" {
    const a = std.testing.allocator;
    const dump =
        "COPY auth.users (id, encrypted_password, email, bad_utf8) FROM stdin;\n" ++
        "u1\t\\xzz_invalid_escape\talice@example.test\t\\xff\n" ++
        "u2\ttrailing_backslash\\\t\\N\t\\400\n" ++
        "\\.\n" ++
        "COPY public.notes (id, body) FROM stdin;\n" ++
        "n1\thello\n" ++
        "\\.\n";

    var reader: std.Io.Reader = .fixed(dump);
    var stream = pg_copy.Stream.init(a, &reader);
    defer stream.deinit();

    var row_idx: usize = 0;
    while (try stream.next()) |event| {
        switch (event) {
            .table_start => |header| {
                if (std.mem.eql(u8, header.table, "users")) {
                    try stream.selectColumns(&.{ "id", "email" });
                }
            },
            .row => |row| {
                row_idx += 1;
                if (row_idx == 1) {
                    try std.testing.expectEqual(@as(usize, 2), row.columns.len);
                    try std.testing.expectEqualStrings("id", row.columns[0]);
                    try std.testing.expectEqualStrings("email", row.columns[1]);
                    try std.testing.expectEqualStrings("u1", row.values[0].?);
                    try std.testing.expectEqualStrings("alice@example.test", row.values[1].?);
                } else if (row_idx == 2) {
                    try std.testing.expectEqualStrings("u2", row.values[0].?);
                    try std.testing.expect(row.values[1] == null);
                } else if (row_idx == 3) {
                    // Column filter must reset automatically after table_end.
                    try std.testing.expectEqualStrings("notes", row.table);
                    try std.testing.expectEqual(@as(usize, 2), row.columns.len);
                    try std.testing.expectEqualStrings("n1", row.values[0].?);
                    try std.testing.expectEqualStrings("hello", row.values[1].?);
                }
            },
            .table_end => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 3), row_idx);

    // Field count mismatch must still fail even when the missing field is excluded.
    const bad_count =
        "COPY auth.users (id, secret, email) FROM stdin;\n" ++
        "u1\ttoo_few\n" ++
        "\\.\n";
    var bad_reader: std.Io.Reader = .fixed(bad_count);
    var bad_stream = pg_copy.Stream.init(a, &bad_reader);
    defer bad_stream.deinit();
    _ = try bad_stream.next(); // table_start
    try bad_stream.selectColumns(&.{"id"});
    try std.testing.expectError(error.CopyFieldCountMismatch, bad_stream.next());
}

test "TableRule allowed_columns filters columns and skips decoding malformed excluded columns" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-allowcols");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    // Excluded columns contain invalid escapes, invalid UTF-8, and invalid JSON.
    // Because excluded columns must never be decoded or parsed, projection must succeed.
    const dump =
        "COPY public.accounts (id, secret_hash, email, metadata, raw_blob) FROM stdin;\n" ++
        "a1\t\\xzz_never_decoded\tuser@example.test\tnot-valid-json\t\\xff\\400\\\n" ++
        "\\.\n";

    var reader: std.Io.Reader = .fixed(dump);
    var proj = try pg_copy.project(a, io, &reader, .{
        .output_dir = root,
        .json_columns = &.{"metadata"},
        .table_rules = &.{
            .{
                .source_table = "accounts",
                .allowed_columns = &.{ "id", "email", "nonexistent_optional_col" },
                .require_non_empty_row = true,
            },
        },
    });
    defer proj.deinit(a);

    try std.testing.expectEqual(@as(u64, 1), proj.totalRows());
    try std.testing.expectEqual(@as(?u64, 1), proj.rowCount("accounts"));

    const path = try std.fmt.allocPrint(a, "{s}/data/accounts.part-0001.ndjson", .{root});
    defer a.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096));
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 2), obj.count());
    try std.testing.expectEqualStrings("a1", obj.get("id").?.string);
    try std.testing.expectEqualStrings("user@example.test", obj.get("email").?.string);
    try std.testing.expect(obj.get("secret_hash") == null);
    try std.testing.expect(obj.get("metadata") == null);
    try std.testing.expect(obj.get("raw_blob") == null);

    // Extra field in excluded tail must still fail with CopyFieldCountMismatch.
    const bad_dir = try std.fmt.allocPrint(a, "{s}/bad", .{root});
    defer a.free(bad_dir);
    var bad_reader: std.Io.Reader = .fixed(
        "COPY public.accounts (id, secret) FROM stdin;\n" ++
            "a1\tignored\textra\n" ++
            "\\.\n",
    );
    try std.testing.expectError(error.CopyFieldCountMismatch, pg_copy.project(a, io, &bad_reader, .{
        .output_dir = bad_dir,
        .table_rules = &.{
            .{
                .source_table = "accounts",
                .allowed_columns = &.{"id"},
            },
        },
    }));
}

test "TableRule require_non_empty_row fails with MissingProjectedFields when all columns filtered out" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-nonempty");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const dump_with_row =
        "COPY public.secrets (secret_a, secret_b) FROM stdin;\n" ++
        "\\xzz\t\\xff\n" ++
        "\\.\n";

    // With require_non_empty_row = true, a row with 0 emitted fields must fail.
    const fail_dir = try std.fmt.allocPrint(a, "{s}/fail", .{root});
    defer a.free(fail_dir);
    var r1: std.Io.Reader = .fixed(dump_with_row);
    try std.testing.expectError(error.MissingProjectedFields, pg_copy.project(a, io, &r1, .{
        .output_dir = fail_dir,
        .table_rules = &.{
            .{
                .source_table = "secrets",
                .allowed_columns = &.{ "id", "email" },
                .require_non_empty_row = true,
            },
        },
    }));

    // With require_non_empty_row = false (default), a row with 0 emitted fields serializes as `{}`.
    const allow_dir = try std.fmt.allocPrint(a, "{s}/allow", .{root});
    defer a.free(allow_dir);
    var r2: std.Io.Reader = .fixed(dump_with_row);
    var proj_empty_obj = try pg_copy.project(a, io, &r2, .{
        .output_dir = allow_dir,
        .table_rules = &.{
            .{
                .source_table = "secrets",
                .allowed_columns = &.{},
                .require_non_empty_row = false,
            },
        },
    });
    defer proj_empty_obj.deinit(a);
    const out_path = try std.fmt.allocPrint(a, "{s}/data/secrets.part-0001.ndjson", .{allow_dir});
    defer a.free(out_path);
    const out_bytes = try std.Io.Dir.cwd().readFileAlloc(io, out_path, a, .limited(1024));
    defer a.free(out_bytes);
    try std.testing.expectEqualStrings("{}\n", out_bytes);

    // An empty table (0 rows) with require_non_empty_row = true succeeds cleanly.
    const zero_rows_dir = try std.fmt.allocPrint(a, "{s}/zero", .{root});
    defer a.free(zero_rows_dir);
    var r3: std.Io.Reader = .fixed("COPY public.secrets (secret_a) FROM stdin;\n\\.\n");
    var proj_zero = try pg_copy.project(a, io, &r3, .{
        .output_dir = zero_rows_dir,
        .table_rules = &.{
            .{
                .source_table = "secrets",
                .allowed_columns = &.{"id"},
                .require_non_empty_row = true,
            },
        },
    });
    defer proj_zero.deinit(a);
    try std.testing.expectEqual(@as(?u64, 0), proj_zero.rowCount("secrets"));
}

test "TableRule distinguishes required tables from optional tables" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-required");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const only_base =
        "COPY public.accounts (id) FROM stdin;\n" ++
        "acc-1\n" ++
        "\\.\n";

    // Optional extension table omitted -> succeeds.
    const ok_dir = try std.fmt.allocPrint(a, "{s}/ok", .{root});
    defer a.free(ok_dir);
    var r1: std.Io.Reader = .fixed(only_base);
    var proj = try pg_copy.project(a, io, &r1, .{
        .allowed_tables = &.{"accounts"},
        .table_rules = &.{
            .{ .source_table = "audit_logs", .required = false },
        },
        .output_dir = ok_dir,
    });
    defer proj.deinit(a);
    try std.testing.expectEqual(@as(?u64, 1), proj.rowCount("accounts"));
    try std.testing.expect(proj.rowCount("audit_logs") == null);

    // Missing required TableRule -> fails with MissingAllowedTables even if require_all_allowed_tables = false.
    const miss_dir = try std.fmt.allocPrint(a, "{s}/miss", .{root});
    defer a.free(miss_dir);
    var r2: std.Io.Reader = .fixed(only_base);
    try std.testing.expectError(error.MissingAllowedTables, pg_copy.project(a, io, &r2, .{
        .output_dir = miss_dir,
        .require_all_allowed_tables = false,
        .table_rules = &.{
            .{ .source_table = "accounts", .required = true },
            .{ .source_table = "ledger", .required = true },
            .{ .source_table = "audit_logs", .required = false },
        },
    }));
}

test "TableRule supports output_table renaming, per-table schemas, and per-table json_columns" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-rename");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const dump =
        "COPY public.events (id, metadata) FROM stdin;\n" ++
        "e1\t{\"k\":\"v\"}\n" ++
        "\\.\n" ++
        "COPY auth.users (id, email, encrypted_password, claims, metadata) FROM stdin;\n" ++
        "u1\tu@example.test\t\\xzz_bad\t{\"role\":\"admin\"}\tnot-parsed-as-json\n" ++
        "\\.\n" ++
        "COPY public.raw_notes (id, metadata) FROM stdin;\n" ++
        "n1\tplain-text-not-json\n" ++
        "\\.\n";

    var reader: std.Io.Reader = .fixed(dump);
    var proj = try pg_copy.project(a, io, &reader, .{
        .output_dir = root,
        .schema = "public",
        .json_columns = &.{"metadata"},
        .table_rules = &.{
            .{ .source_table = "events", .required = true },
            .{
                .source_table = "users",
                .output_table = "auth_users",
                .schema = "auth",
                .required = true,
                .allowed_columns = &.{ "id", "email", "claims", "metadata" },
                .require_non_empty_row = true,
                .json_columns = &.{"claims"},
            },
            .{
                .source_table = "raw_notes",
                .required = true,
                .json_columns = &.{},
            },
        },
    });
    defer proj.deinit(a);

    try std.testing.expectEqual(@as(usize, 3), proj.files.len);
    try std.testing.expectEqual(@as(?u64, 1), proj.rowCount("events"));
    try std.testing.expectEqual(@as(?u64, 1), proj.rowCount("auth_users"));
    try std.testing.expect(proj.rowCount("users") == null);
    try std.testing.expectEqual(@as(?u64, 1), proj.rowCount("raw_notes"));

    // Verify renamed file path, PartFile.table, and SHA-256.
    try std.testing.expectEqualStrings("auth_users", proj.files[1].table);
    try std.testing.expectEqualStrings("data/auth_users.part-0001.ndjson", proj.files[1].relative_path);
    const auth_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, proj.files[1].relative_path });
    defer a.free(auth_path);
    const actual_hash = try sha256File(io, auth_path);
    try std.testing.expectEqualStrings(&actual_hash, &proj.files[1].sha256);

    const auth_bytes = try std.Io.Dir.cwd().readFileAlloc(io, auth_path, a, .limited(4096));
    defer a.free(auth_bytes);
    var auth_parsed = try std.json.parseFromSlice(std.json.Value, a, auth_bytes, .{});
    defer auth_parsed.deinit();
    const auth_obj = auth_parsed.value.object;
    try std.testing.expectEqualStrings("u1", auth_obj.get("id").?.string);
    try std.testing.expectEqualStrings("admin", auth_obj.get("claims").?.object.get("role").?.string);
    try std.testing.expectEqualStrings("not-parsed-as-json", auth_obj.get("metadata").?.string);
    try std.testing.expect(auth_obj.get("encrypted_password") == null);

    // Verify raw_notes had metadata kept as plain string via `json_columns = &.{}`.
    const notes_path = try std.fmt.allocPrint(a, "{s}/data/raw_notes.part-0001.ndjson", .{root});
    defer a.free(notes_path);
    const notes_bytes = try std.Io.Dir.cwd().readFileAlloc(io, notes_path, a, .limited(4096));
    defer a.free(notes_bytes);
    var notes_parsed = try std.json.parseFromSlice(std.json.Value, a, notes_bytes, .{});
    defer notes_parsed.deinit();
    try std.testing.expectEqualStrings("plain-text-not-json", notes_parsed.value.object.get("metadata").?.string);

    // Unsafe output_table or duplicate output_table in rules must be rejected.
    const err_dir = try std.fmt.allocPrint(a, "{s}/err", .{root});
    defer a.free(err_dir);
    var r_unsafe: std.Io.Reader = .fixed("");
    try std.testing.expectError(error.UnsafeTableName, pg_copy.project(a, io, &r_unsafe, .{
        .output_dir = err_dir,
        .table_rules = &.{.{ .source_table = "users", .output_table = "../bad" }},
    }));

    var r_dup: std.Io.Reader = .fixed("");
    try std.testing.expectError(error.DuplicateAllowedTable, pg_copy.project(a, io, &r_dup, .{
        .output_dir = err_dir,
        .table_rules = &.{
            .{ .source_table = "users", .schema = "public", .output_table = "same_out" },
            .{ .source_table = "users", .schema = "auth", .output_table = "same_out" },
        },
    }));

    // Wrong schema for a table that exists in another schema returns DisallowedSchema.
    var r_schema: std.Io.Reader = .fixed("COPY public.users (id) FROM stdin;\n1\n\\.\n");
    try std.testing.expectError(error.DisallowedSchema, pg_copy.project(a, io, &r_schema, .{
        .output_dir = err_dir,
        .table_rules = &.{
            .{ .source_table = "events", .schema = "public" },
            .{ .source_table = "users", .schema = "auth", .output_table = "auth_users" },
        },
    }));
}

test "on_row supports conditional field redaction, arena mutations, part sizing, and error propagation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-onrow");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const State = struct {
        seen_rows: usize = 0,
        redacted_rows: usize = 0,
        fail_on_id: ?[]const u8 = null,

        fn transform(
            ctx: ?*anyopaque,
            row_alloc: std.mem.Allocator,
            output_table: []const u8,
            row: *std.json.ObjectMap,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.seen_rows += 1;
            if (self.fail_on_id) |bad_id| {
                if (row.get("id")) |id_val| {
                    if (id_val == .string and std.mem.eql(u8, id_val.string, bad_id)) {
                        return error.CustomRowRejected;
                    }
                }
            }
            if (std.mem.eql(u8, output_table, "uploads")) {
                const owner = row.get("owner_id");
                const missing_owner = owner == null or owner.? == .null or
                    (owner.? == .string and owner.?.string.len == 0);
                if (missing_owner) {
                    _ = row.orderedRemove("original_filename");
                    self.redacted_rows += 1;
                }
                const tag = try std.fmt.allocPrint(row_alloc, "tbl:{s}", .{output_table});
                try row.put(row_alloc, "source_tag", .{ .string = tag });
            }
        }
    };

    const dump =
        "COPY public.uploads (id, owner_id, original_filename, metadata) FROM stdin;\n" ++
        "u1\towner-1\treport.csv\t{\"v\":1}\n" ++
        "u2\t\\N\tprivate-anon.csv\t{\"v\":2}\n" ++
        "u3\t\tempty-owner.csv\t\\N\n" ++
        "\\.\n";

    var state: State = .{};
    const ok_dir = try std.fmt.allocPrint(a, "{s}/ok", .{root});
    defer a.free(ok_dir);
    var r1: std.Io.Reader = .fixed(dump);
    var proj = try pg_copy.project(a, io, &r1, .{
        .output_dir = ok_dir,
        .json_columns = &.{"metadata"},
        .on_row = State.transform,
        .on_row_ctx = &state,
        .table_rules = &.{
            .{
                .source_table = "uploads",
                .allowed_columns = &.{ "id", "owner_id", "original_filename", "metadata" },
                .require_non_empty_row = true,
            },
        },
    });
    defer proj.deinit(a);

    try std.testing.expectEqual(@as(usize, 3), state.seen_rows);
    try std.testing.expectEqual(@as(usize, 2), state.redacted_rows);

    const out_path = try std.fmt.allocPrint(a, "{s}/data/uploads.part-0001.ndjson", .{ok_dir});
    defer a.free(out_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, out_path, a, .limited(8192));
    defer a.free(content);

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    {
        var p = try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{});
        defer p.deinit();
        const obj = p.value.object;
        try std.testing.expectEqualStrings("u1", obj.get("id").?.string);
        try std.testing.expectEqualStrings("report.csv", obj.get("original_filename").?.string);
        try std.testing.expectEqualStrings("tbl:uploads", obj.get("source_tag").?.string);
        try std.testing.expectEqual(@as(i64, 1), obj.get("metadata").?.object.get("v").?.integer);
    }
    {
        var p = try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{});
        defer p.deinit();
        const obj = p.value.object;
        try std.testing.expectEqualStrings("u2", obj.get("id").?.string);
        try std.testing.expect(obj.get("owner_id").? == .null);
        try std.testing.expect(obj.get("original_filename") == null);
        try std.testing.expectEqualStrings("tbl:uploads", obj.get("source_tag").?.string);
    }
    {
        var p = try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{});
        defer p.deinit();
        const obj = p.value.object;
        try std.testing.expectEqualStrings("u3", obj.get("id").?.string);
        try std.testing.expectEqualStrings("", obj.get("owner_id").?.string);
        try std.testing.expect(obj.get("original_filename") == null);
    }
    try std.testing.expect(lines.next() == null);

    // Transform errors must propagate cleanly without memory leaks.
    var fail_state: State = .{ .fail_on_id = "u2" };
    const fail_dir = try std.fmt.allocPrint(a, "{s}/fail", .{root});
    defer a.free(fail_dir);
    var r2: std.Io.Reader = .fixed(dump);
    try std.testing.expectError(error.CustomRowRejected, pg_copy.project(a, io, &r2, .{
        .output_dir = fail_dir,
        .json_columns = &.{"metadata"},
        .on_row = State.transform,
        .on_row_ctx = &fail_state,
        .allowed_tables = &.{"uploads"},
    }));

    // Post-transform expansion exceeding part_limit_bytes fails with SourceRowTooLarge.
    const Expander = struct {
        fn expand(
            _: ?*anyopaque,
            row_alloc: std.mem.Allocator,
            _: []const u8,
            row: *std.json.ObjectMap,
        ) anyerror!void {
            const big = try row_alloc.alloc(u8, 64);
            @memset(big, 'x');
            try row.put(row_alloc, "padded", .{ .string = big });
        }
    };
    const big_dir = try std.fmt.allocPrint(a, "{s}/big", .{root});
    defer a.free(big_dir);
    var r3: std.Io.Reader = .fixed("COPY public.uploads (id) FROM stdin;\n1\n\\.\n");
    try std.testing.expectError(error.SourceRowTooLarge, pg_copy.project(a, io, &r3, .{
        .output_dir = big_dir,
        .part_limit_bytes = 32,
        .on_row = Expander.expand,
        .allowed_tables = &.{"uploads"},
    }));
}

test "Projector combines multiple schemas into one Projection and rejects cross-stream duplicates" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(a, io, "zig-pg-copy-multistream");
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const public_dump =
        "-- public schema dump\n" ++
        "COPY public.accounts (id, metadata) FROM stdin;\n" ++
        "acc-1\t{\"tier\":\"pro\"}\n" ++
        "\\.\n" ++
        "COPY public.uploads (id, owner_id, original_filename) FROM stdin;\n" ++
        "up-1\t\\N\tsecret.txt\n" ++
        "\\.\n";

    const auth_dump =
        "-- auth schema dump\n" ++
        "COPY auth.users (id, encrypted_password, email) FROM stdin;\n" ++
        "u-1\t\\xzz_secret_hash\talice@example.test\n" ++
        "u-2\t\\xff_secret_hash\tbob@example.test\n" ++
        "\\.\n" ++
        "COPY auth.identities (user_id, provider, provider_id, secret_token) FROM stdin;\n" ++
        "u-1\temail\tu-1\t\\400_ignored\n" ++
        "\\.\n";

    const Redactor = struct {
        fn onRow(
            _: ?*anyopaque,
            _: std.mem.Allocator,
            output_table: []const u8,
            row: *std.json.ObjectMap,
        ) anyerror!void {
            if (std.mem.eql(u8, output_table, "uploads")) {
                if (row.get("owner_id")) |v| {
                    if (v == .null or (v == .string and v.string.len == 0)) {
                        _ = row.orderedRemove("original_filename");
                    }
                }
            }
        }
    };

    const ok_dir = try std.fmt.allocPrint(a, "{s}/ok", .{root});
    defer a.free(ok_dir);
    {
        var projector = try pg_copy.Projector.init(a, io, .{
            .output_dir = ok_dir,
            .part_limit_bytes = 1024,
            .json_columns = &.{"metadata"},
            .on_row = Redactor.onRow,
        });
        defer projector.deinit();

        var pub_reader: std.Io.Reader = .fixed(public_dump);
        try projector.projectStream(&pub_reader, .{
            .schema = "public",
            .allowed_tables = &.{"accounts"},
            .table_rules = &.{
                .{
                    .source_table = "uploads",
                    .required = false,
                    .allowed_columns = &.{ "id", "owner_id", "original_filename" },
                    .require_non_empty_row = true,
                },
                .{
                    .source_table = "optional_missing",
                    .required = false,
                },
            },
        });

        try std.testing.expect(projector.hasTable("accounts"));
        try std.testing.expect(projector.hasTable("uploads"));
        try std.testing.expect(!projector.hasTable("optional_missing"));
        try std.testing.expect(!projector.hasTable("auth_users"));

        var auth_reader: std.Io.Reader = .fixed(auth_dump);
        try projector.projectStream(&auth_reader, .{
            .schema = "auth",
            .table_rules = &.{
                .{
                    .source_table = "users",
                    .output_table = "auth_users",
                    .required = true,
                    .allowed_columns = &.{ "id", "email" },
                    .require_non_empty_row = true,
                },
                .{
                    .source_table = "identities",
                    .output_table = "auth_identities",
                    .required = true,
                    .allowed_columns = &.{ "user_id", "provider", "provider_id" },
                    .require_non_empty_row = true,
                },
            },
        });

        try std.testing.expect(projector.hasTable("auth_users"));
        try std.testing.expect(projector.hasTable("auth_identities"));

        var projection = try projector.finish();
        defer projection.deinit(a);

        // Further operations after finish() must fail cleanly.
        try std.testing.expectError(error.ProjectorAlreadyFinished, projector.finish());
        var extra_reader: std.Io.Reader = .fixed("");
        try std.testing.expectError(
            error.ProjectorAlreadyFinished,
            projector.projectStream(&extra_reader, .{}),
        );

        try std.testing.expectEqual(@as(usize, 4), projection.files.len);
        try std.testing.expectEqual(@as(usize, 4), projection.table_counts.len);
        try std.testing.expectEqual(@as(u64, 5), projection.totalRows());
        try std.testing.expectEqual(@as(?u64, 1), projection.rowCount("accounts"));
        try std.testing.expectEqual(@as(?u64, 1), projection.rowCount("uploads"));
        try std.testing.expectEqual(@as(?u64, 2), projection.rowCount("auth_users"));
        try std.testing.expectEqual(@as(?u64, 1), projection.rowCount("auth_identities"));

        // Verify SHA-256 and byte sizes of all combined parts across both streams.
        for (projection.files) |part| {
            const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ ok_dir, part.relative_path });
            defer a.free(full);
            const stat = try std.Io.Dir.cwd().statFile(io, full, .{});
            try std.testing.expectEqual(part.bytes, stat.size);
            const actual_hash = try sha256File(io, full);
            try std.testing.expectEqualStrings(&actual_hash, &part.sha256);
        }

        // Verify redaction happened in public stream's uploads part.
        const uploads_path = try std.fmt.allocPrint(a, "{s}/data/uploads.part-0001.ndjson", .{ok_dir});
        defer a.free(uploads_path);
        const uploads_bytes = try std.Io.Dir.cwd().readFileAlloc(io, uploads_path, a, .limited(4096));
        defer a.free(uploads_bytes);
        var up_parsed = try std.json.parseFromSlice(std.json.Value, a, uploads_bytes, .{});
        defer up_parsed.deinit();
        try std.testing.expect(up_parsed.value.object.get("original_filename") == null);
    }

    // Duplicate logical output table across streams must fail with error.DuplicateTable.
    const dup_dir = try std.fmt.allocPrint(a, "{s}/dup", .{root});
    defer a.free(dup_dir);
    {
        var projector = try pg_copy.Projector.init(a, io, .{ .output_dir = dup_dir });
        defer projector.deinit();

        var s1: std.Io.Reader = .fixed("COPY public.auth_users (id) FROM stdin;\n1\n\\.\n");
        try projector.projectStream(&s1, .{
            .schema = "public",
            .allowed_tables = &.{"auth_users"},
        });

        var s2: std.Io.Reader = .fixed("COPY auth.users (id) FROM stdin;\n2\n\\.\n");
        try std.testing.expectError(error.DuplicateTable, projector.projectStream(&s2, .{
            .schema = "auth",
            .table_rules = &.{
                .{ .source_table = "users", .output_table = "auth_users" },
            },
        }));
    }

    // Missing required table from second stream must fail in finish().
    const miss_dir = try std.fmt.allocPrint(a, "{s}/miss", .{root});
    defer a.free(miss_dir);
    {
        var projector = try pg_copy.Projector.init(a, io, .{ .output_dir = miss_dir });
        defer projector.deinit();

        var s1: std.Io.Reader = .fixed("COPY public.accounts (id) FROM stdin;\n1\n\\.\n");
        try projector.projectStream(&s1, .{
            .schema = "public",
            .allowed_tables = &.{"accounts"},
        });

        var s2: std.Io.Reader = .fixed("");
        try projector.projectStream(&s2, .{
            .schema = "auth",
            .table_rules = &.{
                .{ .source_table = "users", .output_table = "auth_users", .required = true },
            },
        });

        try std.testing.expectError(error.MissingAllowedTables, projector.finish());
    }
}
