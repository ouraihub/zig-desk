const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ui = b.dependency("zigui", .{ .target = target, .optimize = optimize });
    const kit = b.dependency("zig_kit", .{ .target = target, .optimize = optimize, .transport = true });
    const http = kit.module("zig_kit_http");
    const design = kit.module("zig_kit_design");
    const note_editor = kit.module("zig_kit_note_editor");
    const testing_ui = kit.module("zig_kit_testing");
    const nanoui = design.import_table.get("nanoui").?;
    const support = kit.module("zig_kit_support");
    const provider_presets = kit.module("zig_kit_provider_presets");
    const store = b.createModule(.{
        .root_source_file = b.path("src/store.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_kit_support", .module = support },
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_provider_presets", .module = provider_presets },
            .{ .name = "zig_kit_ai_settings", .module = kit.module("zig_kit_ai_settings") },
            .{ .name = "zig_kit_search", .module = kit.module("zig_kit_search") },
            .{ .name = "zig_kit_ai", .module = kit.module("zig_kit_ai") },
        },
    });
    const probe = b.createModule(.{
        .root_source_file = b.path("src/platform_probe.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "nanoui", .module = nanoui },
            .{ .name = "zig_kit_design", .module = design },
        },
    });
    const uia = b.createModule(.{
        .root_source_file = b.path("src/platform/windows/uia/bridge.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    });
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "comctl32", "uiautomationcore", "oleaut32" }) |lib|
            uia.linkSystemLibrary(lib, .{});
    }
    const exe = b.addExecutable(.{
        .name = "zig-desk-platform-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "nanoui", .module = nanoui },
                .{ .name = "platform_probe", .module = probe },
                .{ .name = "uia", .module = uia },
            },
        }),
    });
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run-probe", "Run the probe (--nanoui-snapshot=PATH stays offscreen)")
        .dependOn(&run.step);

    const launcher = b.createModule(.{
        .root_source_file = b.path("src/launcher.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_support", .module = support },
            .{ .name = "zig_kit_model_discovery", .module = kit.module("zig_kit_model_discovery") },
            .{ .name = "zigui_model_provider", .module = ui.module("zigui_model_provider") },
            .{ .name = "zigui_ai", .module = ui.module("zigui_ai") },
            .{ .name = "zigui_agent", .module = ui.module("zigui_agent") },
            .{ .name = "zig_kit_note", .module = kit.module("zig_kit_note") },
            .{ .name = "zig_kit_note_editor", .module = note_editor },
            .{ .name = "zig_kit_ai", .module = kit.module("zig_kit_ai") },
            .{ .name = "zig_kit_ai_ui", .module = kit.module("zig_kit_ai_ui") },
            .{ .name = "store", .module = store },
        },
    });
    const desktop = b.addExecutable(.{
        .name = "zig-desk",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/desktop.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig_kit_support", .module = support },
                .{ .name = "zig_kit_design", .module = design },
                .{ .name = "zig_kit_http", .module = http },
                .{ .name = "launcher", .module = launcher },
                .{ .name = "store", .module = store },
            },
        }),
    });
    if (target.result.os.tag == .windows) desktop.subsystem = .windows;
    b.installArtifact(desktop);
    const run_desktop = b.addRunArtifact(desktop);
    run_desktop.addPassthruArgs();
    b.step("run", "Run the native launcher").dependOn(&run_desktop.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/platform_probe.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "nanoui", .module = nanoui },
            .{ .name = "platform_probe", .module = probe },
            .{ .name = "uia", .module = uia },
            .{ .name = "zig_kit_testing", .module = testing_ui },
        },
    }) });
    const check = b.step("test", "Run native view tests offscreen");
    check.dependOn(&b.addRunArtifact(tests).step);
    const launcher_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/launcher.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_kit_support", .module = support },
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_testing", .module = testing_ui },
            .{ .name = "launcher", .module = launcher },
            .{ .name = "store", .module = store },
        },
    }) });
    const locale_d0 = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/locale_d0.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_testing", .module = testing_ui },
        },
    }) });
    check.dependOn(&b.addRunArtifact(locale_d0).step);
    const locale_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/locale.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_kit_design", .module = design }},
    }) });
    check.dependOn(&b.addRunArtifact(locale_tests).step);
    check.dependOn(&b.addRunArtifact(launcher_tests).step);
    const provider_tests = b.createModule(.{
        .root_source_file = b.path("tests/provider_create.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_testing", .module = testing_ui },
            .{ .name = "launcher", .module = launcher },
            .{ .name = "store", .module = store },
        },
    });
    check.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = provider_tests })).step);
    const store_child = b.addExecutable(.{
        .name = "store-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/store_child.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "store", .module = store },
                .{ .name = "zig_kit_support", .module = support },
            },
        }),
    });
    const store_options = b.addOptions();
    store_options.addOptionPath("child_exe", store_child.getEmittedBin());
    const store_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/store.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "store", .module = store },
            .{ .name = "zig_kit_support", .module = support },
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "store_options", .module = store_options.createModule() },
        },
    }) });
    check.dependOn(&b.addRunArtifact(store_tests).step);
    const sync_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/model_sync.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "store", .module = store },
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_testing", .module = testing_ui },
            .{ .name = "launcher", .module = launcher },
        },
    }) });
    check.dependOn(&b.addRunArtifact(sync_tests).step);
    const search_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/search.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "store", .module = store },
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_testing", .module = testing_ui },
            .{ .name = "zig_kit_http", .module = http },
            .{ .name = "launcher", .module = launcher },
        },
    }) });
    const run_search = b.addRunArtifact(search_tests);
    check.dependOn(&run_search.step);
    b.step("test-search", "Verify native search settings and loopback requests")
        .dependOn(&run_search.step);
    const chat_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/chat.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "store", .module = store },
            .{ .name = "zig_kit_design", .module = design },
            .{ .name = "zig_kit_testing", .module = testing_ui },
            .{ .name = "zig_kit_http", .module = http },
            .{ .name = "launcher", .module = launcher },
        },
    }) });
    const run_chat = b.addRunArtifact(chat_tests);
    check.dependOn(&run_chat.step);
    const chat_check = b.step("test-chat", "Verify conversation UI, requests and recovery");
    chat_check.dependOn(&run_chat.step);
    const feature_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/chat_features.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "store", .module = store },
            .{ .name = "zig_kit_ai_ui", .module = kit.module("zig_kit_ai_ui") },
            .{ .name = "zig_kit_http", .module = http },
            .{ .name = "launcher", .module = launcher },
        },
    }) });
    const run_features = b.addRunArtifact(feature_tests);
    chat_check.dependOn(&run_features.step);
    check.dependOn(&run_features.step);
    const worker_tests = b.addRunArtifact(b.addTest(.{ .root_module = launcher }));
    check.dependOn(&worker_tests.step);
    b.step("test-chat-worker", "Verify chat mailbox ordering and cancellation")
        .dependOn(&worker_tests.step);
    const notes_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/notes.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "launcher", .module = launcher },
            .{ .name = "zig_kit_testing", .module = testing_ui },
        },
    }) }));
    check.dependOn(&notes_tests.step);
    b.step("test-notes", "Verify native notes editing and close protection").dependOn(&notes_tests.step);
    const catalog_tests = b.addTest(.{ .root_module = store });
    check.dependOn(&b.addRunArtifact(catalog_tests).step);
    b.step("test-catalog-store", "Verify persisted catalog and chat storage")
        .dependOn(&b.addRunArtifact(catalog_tests).step);
}
