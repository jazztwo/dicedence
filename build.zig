pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const clap_dep = b.dependency("clap", .{});

    const mod = b.addModule("dicedence", .{
        .root_source_file = b.path("src/lib/root.zig"),
        .target = target,
    });

    const tool = b.addExecutable(.{
        .name = "generate_cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli_params/main.zig"),
            .target = b.graph.host,
        }),
    });

    const tool_step = b.addRunArtifact(tool);
    const cli_output = tool_step.addOutputFileArg2("cli_params.zig", .{});

    const cli_params_module = b.createModule(.{
        .root_source_file = cli_output,
    });

    cli_params_module.addImport("clap", clap_dep.module("clap"));

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "dicedence", .module = mod },
        },
    });

    exe_module.addImport("cli_params", cli_params_module);

    exe_module.addAnonymousImport("app", .{
        .root_source_file = createAppZig(b) catch @panic("OOM"),
    });

    // Argument parsing library "clap"
    exe_module.addImport("clap", clap_dep.module("clap"));

    // Wayland stuff for Linux
    {
        const wayland_dep = b.dependency("zig-wayland-native", .{});
        exe_module.addImport("wayland-client", wayland_dep.module("client"));

        const protocol = wayland_dep.module("protocol");

        const scanner = wayland_dep.artifact("wayland-scanner");
        const run = b.addRunArtifact(scanner);
        const output = run.addOutputFileArg2("wayland_protocols.zig", .{});

        run.addFileArg2(wayland_dep.namedLazyPath("wayland-core").path(b, "wayland.xml"), .{});
        run.addFileArg2(wayland_dep.namedLazyPath("wayland-protocols").path(b, "stable/xdg-shell/xdg-shell.xml"), .{});

        exe_module.addImport("wayland-protocols", b.createModule(.{
            .root_source_file = output,
            .imports = &.{.{ .name = "protocol", .module = protocol }},
        }));
    }

    const exe_name = b.allocator.print("{s}-{s}-{s}-{s}", .{
        zon.cli_name,
        @tagName(optimize),
        @tagName(target.result.cpu.arch),
        @tagName(target.result.os.tag),
    }) catch @panic("OOM");

    const exe = b.addExecutable(.{
        .name = exe_name,
        .root_module = exe_module,
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const mod_tests = b.addTest(.{
        .root_module = mod,

        // Enable `use_llvm` to allow fuzz testing.
        //
        // https://codeberg.org/ziglang/zig/issues/30655
        // https://github.com/ziglang/zig/issues/23423
        .use_llvm = false,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,

        // Ditto.
        .use_llvm = false,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
}

fn createAppZig(b: *std.Build) !std.Build.LazyPath {
    const wf = b.addWriteFiles();

    var allocating: std.Io.Writer.Allocating = .init(b.allocator);
    const w = &allocating.writer;

    try w.print("pub const name = \"{s}\";\n", .{@tagName(zon.name)});
    try w.print("pub const cli_name = \"{s}\";\n", .{zon.cli_name});

    const semver: std.SemanticVersion = try .parse(zon.version);
    try w.print(
        \\
        \\pub const version: std.SemanticVersion = .{{
        \\    .major = {d},
        \\    .minor = {d},
        \\    .patch = {d},
        \\
    , .{ semver.major, semver.minor, semver.patch });

    if (semver.pre) |pre| {
        try w.print("    .pre = \"{s}\",\n", .{pre});
    }
    if (semver.build) |ver_build| {
        try w.print("    .build = \"{s}\",\n", .{ver_build});
    }

    try w.writeAll(
        \\};
        \\
        \\const std = @import("std");
        \\
    );

    return wf.add("app.zig", w.buffered());
}

const std = @import("std");
const zon = @import("build.zig.zon");
