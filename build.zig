const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.1.0-dev");
    options.addOption([]const u8, "index_html", @embedFile("web/index.html"));
    options.addOption(bool, "development_assets", optimize == .Debug);
    options.addOption([]const u8, "asset_directory", b.root.joinString(b.allocator, "web") catch @panic("OOM"));
    options.addOption([]const u8, "layout_html", @embedFile("web/layout.html"));
    options.addOption([]const u8, "traces_html", @embedFile("web/traces.html"));
    options.addOption([]const u8, "trace_list_item_html", @embedFile("web/trace_list_item.html"));
    options.addOption([]const u8, "trace_detail_html", @embedFile("web/trace_detail.html"));
    options.addOption([]const u8, "trace_detail_span_html", @embedFile("web/trace_detail_span.html"));
    options.addOption([]const u8, "resource_detail_html", @embedFile("web/resource_detail.html"));
    options.addOption([]const u8, "scope_detail_html", @embedFile("web/scope_detail.html"));
    options.addOption([]const u8, "logs_html", @embedFile("web/logs.html"));
    options.addOption([]const u8, "log_list_item_html", @embedFile("web/log_list_item.html"));
    options.addOption([]const u8, "log_detail_html", @embedFile("web/log_detail.html"));
    options.addOption([]const u8, "metrics_html", @embedFile("web/metrics.html"));
    options.addOption([]const u8, "metric_list_item_html", @embedFile("web/metric_list_item.html"));
    options.addOption([]const u8, "metric_detail_html", @embedFile("web/metric_detail.html"));
    options.addOption([]const u8, "metric_detail_point_html", @embedFile("web/metric_detail_point.html"));
    options.addOption([]const u8, "status_html", @embedFile("web/status.html"));
    options.addOption([]const u8, "app_css", @embedFile("web/app.css"));
    options.addOption([]const u8, "app_js", @embedFile("web/app.js"));
    const options_module = options.createModule();

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("build_options", options_module);
    module.addImport("otlp_dotnet_fixture", b.createModule(.{
        .root_source_file = b.path("testdata/otlp_dotnet.zig"),
    }));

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
