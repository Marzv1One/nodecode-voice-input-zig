const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "realtime-stt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run realtime-stt");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    const fake_ffmpeg = b.addExecutable(.{
        .name = "fake-ffmpeg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fake_ffmpeg.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const integration = b.addSystemCommand(&.{ "python3", "tests/mock_e2e.py" });
    integration.addArtifactArg(exe);
    integration.addArtifactArg(fake_ffmpeg);
    const integration_step = b.step("test-integration", "Run local mock WebSocket integration tests");
    integration_step.dependOn(&integration.step);
}
