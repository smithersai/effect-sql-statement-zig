const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.addModule("effect_sql_statement", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Test SQL statement compilation").dependOn(&b.addRunArtifact(tests).step);

    const example = b.addExecutable(.{
        .name = "migration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/migration.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "effect_sql_statement", .module = mod }},
        }),
    });
    b.installArtifact(example);
    b.step("run", "Print the migration insert").dependOn(&b.addRunArtifact(example).step);
}
