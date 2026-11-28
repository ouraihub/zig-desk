//! Native catalog view. Mutations are submitted as intents and run outside drawing.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const space = design.tokens.space;
const Roles = design.theme.Roles;
const catalog = @import("store").model_catalog;
const draft_view = @import("draft.zig");
const Draft = draft_view.Draft;
const Kind = catalog.Kind;
const Ref = catalog.Ref;
const button = @import("controls.zig").button;

const route_ui = @import("route_dialog.zig");
const provider_ui = @import("provider_dialog.zig");
const key_ui = @import("key_dialog.zig");
const View = @import("view.zig").View;

pub const Editor = struct {
    snapshot: ?catalog.Snapshot = null,
    provider: ?[]u8 = null,
    endpoint: ?[]u8 = null,
    draft: ?Draft = null,
    confirmation: ?Ref = null,
    pending: ?Intent = null,
    problem: ?Problem = null,
    generation: u64 = 0,
    catalog_revision: u64 = 0,
    view: View = .{},
    route_dialog: ?route_ui.State = null,
    provider_dialog: ?provider_ui.State = null,
    key_dialog: ?key_ui.State = null,
    model_dialog: ?@import("model_dialog.zig").State = null,
    restore_focus: ?u64 = null,
    detection: @import("detection_job.zig").State = .{},
    sync_dialog: ?@import("sync_dialog.zig").State = null,
    sync_after_detect: bool = false, // "同步模型" opens the picker when its detection succeeds.

    pub const Intent = union(enum) {
        reload,
        save,
        toggle: catalog.Mutation,
        delete: Ref,
        open_key_site: []const u8,
        copy_text: []const u8,
        copy_key: Ref,
        reveal_key: Ref,
        save_first_key: []const u8, // Endpoint ID borrowed from the pending snapshot.
        create_provider,
        pick_provider_image,
        detect: []const u8,
        cancel_detection,
        sync: []const u8, // Detect the route, then open the picker.
        /// One model, or a whole list group when `group` is set; saves at once.
        remove_models: struct { endpoint_id: []const u8, model_id: []const u8 = "", group: ?[]const u8 = null },
        sync_toggle: usize, // Candidate index in the open picker.
        sync_bulk: bool, // Add (true) or remove every shown candidate.
        sync_type: struct { index: usize, purpose: catalog.Purpose },
        close_sync,
    };

    pub const Problem = struct {
        code: Code,
        trace: ?[24]u8 = null,
    };

    pub const Code = enum {
        input,
        duplicate,
        missing,
        read,
        write,
        credential,
        queue,
        memory,
        uncertain,
        open_link,
        preset_protected,
        avatar_image,
        copy_failed,
        reveal_failed,

        pub fn message(code: Code) []const u8 {
            return switch (code) {
                .input => "请检查输入：名称、API 基地址、密钥或模型参数无效。",
                .duplicate => "此线路已经有相同 ID 的模型。",
                .missing => "条目已不存在，请重新加载。",
                .read => "无法读取目录，请重新加载。",
                .write => "保存未完成。请检查存储后重试。",
                .credential => "无法保护密钥；没有保存明文。请重新输入后重试。",
                .queue => "操作未提交，请重试。",
                .open_link => "无法打开取钥页面。",
                .preset_protected => "预设服务商不能删除。",
                .avatar_image => "无法读取头像。请选择不超过 512 KiB、边长不超过 1024 的 PNG、JPEG 或 GIF。",
                .copy_failed => "无法复制密钥，请重试。",
                .reveal_failed => "无法读取已保存的密钥，请重试。",
                .memory => "无法分配编辑空间，请重试。",
                .uncertain => "无法确认保存结果，请重新打开应用并检查已保存的目录。",
            };
        }
    };

    pub fn deinit(e: *Editor, a: std.mem.Allocator) void {
        e.pending = null;
        e.leave(a);
        e.view.deinit();
        if (e.snapshot) |*snapshot| snapshot.deinit();
        e.snapshot = null;
    }

    pub fn leave(e: *Editor, a: std.mem.Allocator) void {
        if (e.pending != null) return;
        e.closeSync();
        e.key_dialog = null;
        e.closeDraft();
        e.confirmation = null;
        e.route_dialog = null;
        e.restore_focus = null;
        if (e.problem == null or e.problem.?.code != .uncertain) e.problem = null;
        e.clearSelection(a, .provider);
    }

    fn clearSelection(e: *Editor, a: std.mem.Allocator, kind: Kind) void {
        e.closeSync();
        e.detection.discard();
        if (e.key_dialog != null) e.dismissKeys();
        e.view.clearRoute();
        if (e.endpoint) |id| a.free(id);
        e.endpoint = null;
        if (kind == .provider) {
            if (e.provider) |id| a.free(id);
            e.provider = null;
        }
    }

    pub fn closeDraft(e: *Editor) void {
        if (e.draft) |*draft| draft.deinit();
        e.draft = null;
        if (e.provider_dialog) |*state| state.deinit();
        e.provider_dialog = null;
        e.model_dialog = null;
    }

    pub fn clearSecret(e: *Editor) void {
        if (e.draft) |*draft| {
            if (draft.secret.text().len != 0) draft.secret_required = true;
            draft.clearSecret();
        }
    }

    /// A sync picker survives reloads of its own route: each +/− commits and reloads.
    pub fn replace(e: *Editor, snapshot: catalog.Snapshot, a: std.mem.Allocator) void {
        // Selection changes still close it through `clearSelection`.
        const keep_sync = if (e.sync_dialog) |state| find(snapshot.endpoints, state.endpoint_id) != null else false;
        if (!keep_sync) {
            e.closeSync();
            e.detection.discard();
        }
        e.view.hideKey();
        e.confirmation = null;
        e.view.provider_menu = null;
        if (e.route_dialog != null) e.dismissRouteDialog();
        if (e.snapshot) |*previous| previous.deinit();
        e.snapshot = snapshot;
        e.catalog_revision +%= 1;
        if (e.provider != null and find(snapshot.providers, e.provider) == null) {
            e.clearSelection(a, .provider);
        } else if (e.endpoint != null and find(snapshot.endpoints, e.endpoint) == null) {
            e.clearSelection(a, .endpoint);
        }
    }

    pub fn invalidate(e: *Editor, a: std.mem.Allocator) void {
        e.closeDraft();
        e.confirmation = null;
        e.route_dialog = null;
        e.view.provider_menu = null;
        e.clearSelection(a, .provider);
        if (e.snapshot) |*snapshot| snapshot.deinit();
        e.snapshot = null;
        e.catalog_revision +%= 1;
    }

    pub fn mutation(e: *Editor, a: std.mem.Allocator) !catalog.Mutation {
        const d = if (e.draft) |*draft| draft else return error.InvalidInput;
        const id = if (d.existing) d.id.text() else null;
        return switch (d.kind) {
            .provider => .{ .provider = .{ .id = id, .name = d.name.text() } },
            .endpoint => .{ .endpoint = .{
                .id = id,
                .provider_id = (e.selectedProvider(e.snapshot orelse return error.InvalidInput) orelse
                    return error.InvalidInput).id,
                .name = std.mem.trim(u8, d.name.text(), " \t\r\n"),
                .base_url = std.mem.trim(u8, d.secondary.text(), " \t\r\n"),
                .protocol = d.protocol,
            } },
            .key => if (d.secret_required and d.keyText().len == 0)
                error.SecretUnavailable
            else
                .{ .key = .{
                    .id = id,
                    .endpoint_id = (e.activeRoute() orelse return error.InvalidInput).id,
                    .label = std.mem.trim(u8, d.name.text(), " \t\r\n"),
                    .secret = d.keyText(),
                } },
            .model => .{
                .model = .{
                    .existing = d.existing,
                    .endpoint_id = (e.activeRoute() orelse return error.InvalidInput).id,
                    // Model identity is exact; never normalize it on save.
                    .model_id = d.id.text(),
                    .settings_json = try d.fields.encode(a, d.id.text()),
                },
            },
        };
    }

    pub fn draw(e: *Editor, c: *ui.Context, r: Roles, allocator: ?std.mem.Allocator, width: f32) ?Intent {
        const panel = ui.div(c).column().wFull().gap(space.md);
        defer panel.end();
        design.pageHeading(c, r, "模型服务", "");
        const a = allocator orelse {
            hint(c, r, "未打开应用数据目录，无法编辑模型服务。");
            return null;
        };
        if (e.hasDialog()) return e.view.draw(e, c, r, a, e.snapshot orelse return null, width);
        if (e.problem) |problem| {
            ui.text(c, problem.code.message(), .{ .color = r.danger, .wrap = true });
            ui.text(c, @tagName(problem.code), .{ .color = r.text_subtle, .size = 12 });
            if (problem.trace) |trace| ui.textf(c, .{ .wrap = true }, "TraceId: {s}", .{&trace});
        }
        if (e.pending != null) {
            hint(c, r, "正在保存或读取目录…");
            return null;
        }
        const snapshot = e.snapshot orelse {
            if (e.problem) |problem| if (problem.code == .uncertain) return null;
            if (button(c, "重新加载模型服务", .{}).clicked) return .reload;
            return null;
        };
        if (e.confirmation) |ref| {
            hint(c, r, switch (ref.kind) {
                .provider => "删除服务商会同时删除其线路、密钥和模型。",
                .endpoint => "删除线路会同时删除其密钥和模型。",
                .key => "删除此密钥？此操作不可撤销。",
                .model => "删除此模型？此操作不可撤销。",
            });
            const buttons = ui.div(c).row().gap(space.xs);
            defer buttons.end();
            if (button(c, "确认删除", .{ .variant = .danger }).clicked) return .{ .delete = ref };
            if (button(c, "取消删除", .{}).clicked) e.confirmation = null;
            return null;
        }
        if (e.draft) |*draft| if (draft.kind == .provider) return e.drawDraft(c, draft);
        return e.view.draw(e, c, r, a, snapshot, width);
    }

    fn drawDraft(e: *Editor, c: *ui.Context, d: *Draft) ?Intent {
        ui.key(c, c.print("model-draft-{d}", .{e.generation}));
        const form = section(c);
        defer form.end();
        ui.text(c, "服务商资料", design.tokens.text.heading);
        var save = false;
        {
            const actions = ui.div(c).row().gap(space.xs);
            defer actions.end();
            if (button(c, "取消编辑", .{ .variant = .ghost }).clicked) {
                e.closeDraft();
                e.problem = null;
                return null;
            }
            save = button(c, "保存修改", .{ .variant = .primary }).clicked;
        }
        field(c, &d.name, "服务商名称");
        return if (save) .save else null;
    }

    pub fn itemActions(e: *Editor, c: *ui.Context, ref: Ref, edit: []const u8, remove: []const u8) bool {
        const actions = ui.div(c).row().gap(space.xs);
        defer actions.end();
        const clicked = button(c, edit, .{}).clicked;
        if (button(c, remove, .{ .variant = .ghost }).clicked) {
            e.problem = null;
            e.confirmation = ref;
        }
        return clicked;
    }

    pub fn select(e: *Editor, a: std.mem.Allocator, kind: Kind, id: []const u8) void {
        const owned = a.dupe(u8, id) catch {
            e.problem = .{ .code = .memory };
            return;
        };
        e.clearSelection(a, kind);
        if (kind == .provider) e.provider = owned else e.endpoint = owned;
        e.problem = null;
    }

    pub fn start(e: *Editor, options: Draft.Start, a: std.mem.Allocator) void {
        e.closeDraft();
        e.view.clearKey();
        e.problem = null;
        e.draft = Draft.init(options, a) catch |err| {
            e.problem = .{ .code = if (err == error.OutOfMemory) .memory else .read };
            return;
        };
        e.generation +%= 1;
    }

    pub fn startRoute(e: *Editor, line: ?catalog.Endpoint, a: std.mem.Allocator, trigger: u64) void {
        e.start(.{
            .kind = .endpoint,
            .id = if (line) |saved| saved.id else null,
            .name = if (line) |saved| saved.name else "新线路",
            .secondary = if (line) |saved| saved.base_url else "",
            .protocol = if (line) |saved| saved.protocol else .openai_chat,
        }, a);
        if (e.draft != null) e.route_dialog = .{ .trigger = trigger };
    }

    /// Opens "模型设置" for a saved model (`json`) or a new one.
    pub fn startModel(e: *Editor, a: std.mem.Allocator, trigger: u64, id: ?[]const u8, json: ?[]const u8) void {
        e.start(.{ .kind = .model, .id = id, .json = json }, a);
        if (e.draft != null) e.model_dialog = .{ .trigger = trigger };
    }

    pub fn dismissModel(e: *Editor) void {
        if (e.model_dialog) |state| e.restore_focus = state.trigger;
        e.closeDraft();
        e.problem = null;
    }

    pub fn dismissRouteDialog(e: *Editor) void {
        if (e.route_dialog) |state| e.restore_focus = state.trigger;
        e.route_dialog = null;
        e.closeDraft();
        e.confirmation = null;
        e.problem = null;
    }

    pub fn drawDialog(e: *Editor, c: *ui.Context, r: Roles, left: f32, top: f32) ?Intent {
        if (e.sync_dialog != null) return @import("sync_dialog.zig").draw(e, c, r);
        if (e.key_dialog != null) return key_ui.draw(e, c, r);
        if (e.provider_dialog != null) return provider_ui.draw(e, c, r);
        if (e.model_dialog != null) return @import("model_dialog.zig").draw(e, c, r);
        return route_ui.draw(e, c, r, left, top);
    }

    pub fn hasDialog(e: *const Editor) bool {
        return e.route_dialog != null or e.provider_dialog != null or e.key_dialog != null or
            e.sync_dialog != null or e.model_dialog != null;
    }

    pub fn startProvider(e: *Editor, a: std.mem.Allocator, trigger: u64) void {
        e.start(.{ .kind = .provider }, a);
        if (e.draft) |*draft| {
            draft.name.focus();
            e.provider_dialog = .{ .trigger = trigger, .allocator = a };
        }
    }

    pub fn dismissProvider(e: *Editor) void {
        if (e.provider_dialog) |state| e.restore_focus = state.trigger;
        e.closeDraft();
        e.problem = null;
    }

    pub fn showKeys(e: *Editor, a: std.mem.Allocator, trigger: u64) void {
        e.view.clearKey();
        e.problem = null;
        e.key_dialog = .{ .allocator = a, .trigger = trigger };
    }

    pub fn closeSync(e: *Editor) void {
        if (e.sync_dialog) |*state| state.deinit();
        e.sync_dialog = null;
    }

    /// Opens the picker for the last successful detection, preselecting saved models of the route.
    pub fn openSync(e: *Editor, a: std.mem.Allocator, route: []const u8) error{OutOfMemory}!void {
        e.closeSync();
        const ids = e.detection.candidatesFor(route) orelse return;
        e.sync_dialog = try .init(a, e.detection.route, ids, e.snapshot);
    }

    pub fn dismissKeys(e: *Editor) void {
        if (e.key_dialog) |state| e.restore_focus = state.trigger;
        e.key_dialog = null;
        e.closeDraft();
        e.confirmation = null;
        e.problem = null;
    }

    pub fn selectedProvider(e: *const Editor, s: catalog.Snapshot) ?catalog.Provider {
        return find(s.providers, e.provider) orelse if (s.providers.len != 0) s.providers[0] else null;
    }

    pub fn selectedEndpoint(e: *const Editor, s: catalog.Snapshot, provider: catalog.Provider) ?catalog.Endpoint {
        const current = find(s.endpoints, e.endpoint);
        if (current) |line| if (same(line.provider_id, provider.id)) return line;
        for (s.endpoints) |line| if (same(line.provider_id, provider.id)) return line;
        return null;
    }

    pub fn activeRoute(e: *const Editor) ?catalog.Endpoint {
        const snapshot = e.snapshot orelse return null;
        const provider = e.selectedProvider(snapshot) orelse return null;
        return e.selectedEndpoint(snapshot, provider);
    }

    pub fn confirm(e: *Editor, ref: Ref) void {
        e.view.clearKey();
        e.problem = null;
        e.confirmation = ref;
    }
};

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn find(items: anytype, id: ?[]const u8) ?std.meta.Elem(@TypeOf(items)) {
    for (items) |item| if (same(item.id, id orelse return null)) return item;
    return null;
}

pub fn toggle(ref: Ref, enabled: bool) Editor.Intent {
    return .{ .toggle = .{ .toggle = .{ .ref = ref, .enabled = !enabled } } };
}

fn field(c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8) void {
    draft_view.field(c, buffer, label, false);
}

fn section(c: *ui.Context) ui.Div {
    return ui.div(c).column().wFull().gap(space.xs).p(space.xs)
        .rounded(space.xs).border(c.theme.border);
}

fn hint(c: *ui.Context, r: Roles, text: []const u8) void {
    ui.text(c, text, .{ .color = r.text_subtle, .size = 12, .wrap = true });
}
