const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const optimize = b.standardOptimizeOption(.{});

    const fornax_dep = b.dependency("fornax", .{
        .target = target,
        .optimize = optimize,
    });
    const fornax_module = fornax_dep.module("fornax");

    const nic_module = b.createModule(.{
        .root_source_file = b.path("../lib/nic.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "fornax", .module = fornax_module },
        },
    });

    const exe = b.addExecutable(.{
        .name = "dwmac",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "fornax", .module = fornax_module },
                .{ .name = "nic", .module = nic_module },
            },
        }),
    });
    exe.image_base = 0x40000000;

    b.installArtifact(exe);
}
