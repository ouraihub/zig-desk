//! Detection controls report intents; only the host starts network work.
const design = @import("zig_kit_design");
const ui = design.native.ui;
const Editor = @import("editor.zig").Editor;
const compact = @import("controls.zig").compact;

pub fn action(c: *ui.Context, e: *Editor, id: []const u8, dirty: bool) ?Editor.Intent {
    if (e.detection.job != null) {
        if (compact(c, "取消检测", "", .{ .disabled = e.detection.cancelling() }).clicked)
            return .cancel_detection;
    } else if (compact(c, "检测", "", .{
        .disabled = !e.detection.available or dirty or e.draft != null or e.hasDialog(),
        .tooltip = if (!e.detection.available) "检测传输不可用" else if (dirty) "请先保存密钥" else "检测已保存线路的模型列表",
    }).clicked) return .{ .detect = id };
    return null;
}

pub fn status(c: *ui.Context, e: *const Editor, r: design.theme.Roles) void {
    if (e.detection.job != null) {
        const message = if (e.detection.cancelling()) "正在取消检测…" else "正在检测已保存的线路…";
        ui.text(c, message, .{ .size = 12, .color = r.text_muted, .wrap = true });
        return;
    }
    const notice = e.detection.notice orelse return;
    const hint: ui.TextStyle = .{ .size = 12, .color = r.text_muted, .wrap = true };
    const problem: ui.TextStyle = .{ .size = 12, .color = r.danger, .wrap = true };
    const result = switch (notice.result) {
        .remote => |remote| remote,
        .local => |failure| {
            ui.text(c, switch (failure) {
                .storage_read_failed => "无法读取已保存的线路或密钥。",
                .worker_start_failed => "无法启动检测，请重试。",
                .no_enabled_key => "此线路的密钥均已停用，请先启用一把。",
                .invalid_catalog_input => "请检查已保存的 API 地址。",
            }, problem);
            ui.textf(c, hint, "{s} · TraceId: {s}", .{ @tagName(failure), &notice.trace });
            return;
        },
    };
    switch (result) {
        .models => |models| ui.textf(c, hint, "检测到 {d} 个模型；原模型列表未修改。", .{models.len}),
        .status => |code| {
            const message = switch (code) {
                401, 403 => "认证失败，请检查已保存的 API 密钥及权限。",
                404 => "未找到模型列表，请检查 Base URL 和协议。",
                429 => "模型服务限流，请稍后再试。",
                else => "模型服务拒绝请求，请检查线路配置或稍后重试。",
            };
            ui.textf(c, problem, "HTTP {d} · {s}", .{ code, message });
            ui.textf(c, hint, "http_status · TraceId: {s}", .{&notice.trace});
        },
        .failed => |failure| {
            const cancelled = failure == .request_cancelled;
            ui.text(c, switch (failure) {
                .secret_unavailable => "无法解密已保存的密钥，请重新保存密钥。",
                .invalid_catalog_input => "请检查已保存的 API 地址和密钥格式。",
                .transport_failed => "无法访问模型目录，请检查地址、网络或 HTTPS 证书。",
                .response_invalid => "服务未返回有效的模型列表，或分页信息无效。",
                .response_limit => "模型目录超出响应大小或条目数量限制。",
                .request_timeout => "检测超时，请检查网络或稍后重试。",
                .request_cancelled => "已取消检测。",
            }, if (cancelled) hint else problem);
            if (!cancelled) ui.textf(c, hint, "{s} · TraceId: {s}", .{
                @tagName(failure), &notice.trace,
            });
        },
    }
}
