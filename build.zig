const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const development_assets = optimize == .Debug;

    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.1.0-dev");
    options.addOption(bool, "development_assets", development_assets);

    if (development_assets) {
        options.addOption(
            []const u8,
            "asset_directory",
            b.root.joinString(b.allocator, "src/ui/web") catch @panic("OOM"),
        );
    }

    const options_module = options.createModule();

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("build_options", options_module);

    const exe = b.addExecutable(.{ .name = "signalpond", .root_module = module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run Signalpond").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = module });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Build the executable and run unit tests");
    test_step.dependOn(&exe.step);
    test_step.dependOn(&run_tests.step);
}
