const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const pg_copy = b.addModule("pg_copy", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const check = b.step("check", "Compile the pg_copy module for the selected target");
    const object = b.addObject(.{ .name = "pg_copy", .root_module = pg_copy });
    check.dependOn(&object.step);
    b.default_step = check;

    const unit_tests = b.addTest(.{
        .name = "pg_copy-unit-tests",
        .root_module = pg_copy,
    });
    const suite_tests = b.addTest(.{
        .name = "pg_copy-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pg_copy", .module = pg_copy }},
        }),
    });

    const test_step = b.step("test", "Run PostgreSQL COPY parser and projector tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(suite_tests).step);
}
