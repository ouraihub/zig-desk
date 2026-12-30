//! Main-thread chat actions. The worker owns only one immutable request and its mailbox.
const std = @import("std");
const store = @import("store");
const storage = store.chat_storage;
const panel = @import("zig_kit_ai_ui");
const design = @import("zig_kit_design");
const wire = @import("zig_kit_ai");
const diagnostics = @import("zig_kit_support").diagnostics;
const models = @import("models.zig");
const worker = @import("job.zig");
const adjuncts = @import("adjuncts.zig");
const Media = @import("media_task.zig").Task;
const receiving = @import("receiving.zig");
const sending = @import("sending.zig");
const Allocator = std.mem.Allocator;
const equal = std.mem.eql;
const ThumbnailCache = @import("thumbnails.zig");
const catalog_refresh = @import("catalog_refresh.zig");

pub const Intent = panel.Intent;
pub const State = struct {
    view: panel.State = .{},
    pending: ?Intent = null,
    available: bool = false,
    loaded: bool = false,
    close_requested: bool = false,
    history: ?std.heap.ArenaAllocator = null,
    catalog: ?std.heap.ArenaAllocator = null,
    catalog_generation: ?u64 = null,
    model_refresh: catalog_refresh.State = .{},
    model_catalog_changed: bool = false,
    snapshot: panel.Snapshot = .{},
    choices: models.Selection = .{},
    selected: ?i64 = null,
    draft_dirty: bool = false,
    draft_tokens: ?u64 = 0,
    media_job: ?*Media = null,
    paste_sequence: ?u32 = null,
    thumbnails: ThumbnailCache = .{},
    preview: ?struct { value: @import("media.zig").Preview, allocator: Allocator } = null,
    preview_generation: u64 = 0,
    job: ?*worker.Job = null,
    run: ?Run = null,
    notice: []const u8 = "",
    trace: ?[24]u8 = null,
    http_status: ?u16 = null,

    const Run = struct {
        conversation: i64,
        attempt: i64,
        operation: diagnostics.Operation,
        output: std.ArrayList(u8) = .empty,
        terminal: ?worker.Completion = null,
    };

    pub fn db(data: *const store.Data) storage.Store {
        return .{ .db = &data.chat_db };
    }

    pub fn deinit(s: *State) void {
        s.clearPreview();
        s.thumbnails.deinit();
        s.view.deinit();
        if (s.history) |*arena| arena.deinit();
        if (s.catalog) |*arena| arena.deinit();
    }

    pub fn clearPreview(s: *State) void {
        if (s.preview) |*p| p.value.deinit(p.allocator);
        s.preview = null;
    }

    pub fn draw(s: *State, c: *design.native.ui.Context, roles: design.theme.Roles, width: f32) ?Intent {
        var snapshot = s.snapshot;
        if (snapshot.context_tokens) |base| {
            snapshot.context_tokens = if (s.draft_tokens) |draft| base +| draft else null;
        }
        snapshot.notice = s.notice;
        if (snapshot.notice.len == 0 and !s.available) snapshot.notice = "对话传输不可用。";
        if (s.trace) |id| snapshot.detail = if (s.http_status) |code|
            c.print("HTTP {d} · TraceId：{s}", .{ code, &id })
        else
            c.print("TraceId：{s}", .{&id});
        snapshot.busy = s.job != null or if (s.pending) |intent| switch (intent) {
            .load_thumbnail, .choose, .set_default, .refresh_models, .copy_model_refresh_trace => false,
            else => true,
        } else false;
        snapshot.model_refreshing = s.model_refresh.snapshot != null;
        snapshot.model_refresh_notice = s.model_refresh.notice();
        snapshot.model_refresh_trace = s.model_refresh.trace;
        snapshot.can_attach = true;
        snapshot.picking = s.media_job != null;
        snapshot.preview = if (s.preview) |p| p.value.source() else null;
        snapshot.preview_generation = s.preview_generation;
        var thumbnails: [ThumbnailCache.capacity]panel.Thumbnail = undefined;
        snapshot.thumbnails = s.thumbnails.project(&thumbnails);
        snapshot.thumbnail_loading = s.thumbnails.task != null;
        snapshot.cancelling = if (s.job) |j| j.cancel.isCanceled() else false;
        snapshot.save_failed = if (s.run) |r| r.terminal != null else false;
        var rounds: [wire.Activity.round_limit]wire.Activity.Round = undefined;
        if (s.run) |*r| if (s.selected == r.conversation) {
            const entries = c.alloc().dupe(panel.Entry, snapshot.entries) catch return null;
            for (entries) |*entry| if (entry.id == r.attempt) {
                entry.output = r.output.items;
                if (s.job) |job| {
                    entry.progress = job.drawingProgress();
                    entry.rounds = job.project(&rounds);
                } else if (r.terminal) |*done| {
                    entry.rounds = done.details.project(&rounds);
                }
                break;
            };
            snapshot.entries = entries;
        };
        const field = s.view.draft.last_id;
        const paste = field != 0 and c.focus == field and !s.view.draft_marked and s.view.layer == .none and
            !snapshot.busy and !snapshot.picking and !snapshot.save_failed and s.preview == null and
            s.pending == null and !s.close_requested and !c.input.repeat and c.shortcut(.{ .key = 'v', .ctrl = true });
        const intent = s.view.draw(c, roles, snapshot, width);
        if (paste and intent == null) {
            s.paste_sequence = @import("media_windows.zig").pngSequence() orelse return null;
            return .{ .pick_attachment = .image };
        }
        if (intent != null and intent.? == .pick_attachment) s.paste_sequence = null;
        return intent;
    }

    pub fn refresh(s: *State, data: *store.Data, a: Allocator, generation: u64) void {
        if (s.catalog_generation != generation) s.loadModels(data, a, generation) catch {
            s.notice = "无法读取聊天模型。";
        };
        if (s.loaded) return;
        s.reload(data, a) catch {
            s.notice = "无法读取对话历史。";
            return;
        };
        s.loaded = true;
    }

    fn loadModels(s: *State, data: *store.Data, a: Allocator, generation: u64) !void {
        var saved = try data.models().read(a);
        defer saved.deinit();
        try s.installModels(a, saved);
        s.catalog_generation = generation;
    }

    pub fn installModels(s: *State, a: Allocator, saved: store.model_catalog.Snapshot) !void {
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const aa = arena.allocator();
        const display = try models.displayList(aa, saved, .chat);
        const painting = try models.displayList(aa, saved, .image);
        if (s.catalog) |*old| old.deinit();
        s.catalog = arena;
        s.snapshot.models = display;
        s.snapshot.image_models = painting;
        s.choices.project(&s.snapshot);
    }

    pub fn reload(s: *State, data: *const store.Data, a: Allocator) !void {
        const st = db(data);
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const aa = arena.allocator();
        const rows = try st.conversations(aa);
        const extras = st.extrasStore();
        const target = s.selected orelse if (s.history == null and rows.len != 0)
            (try extras.selectedConversation()) orelse rows[0].id
        else
            null;
        const list = try aa.alloc(panel.Conversation, rows.len);
        var current: ?storage.Conversation = null;
        for (list, rows) |*out, row| {
            out.* = .{ .id = row.id, .title = row.title };
            if (row.id == target) current = row;
        }
        const default = try st.defaultChoice(aa);
        const recent = try st.recents(aa);
        const recents = try aa.alloc([]const u8, recent.len);
        for (recents, recent) |*out, row| out.* = row.model;
        const entries = if (current) |row| try st.entries(aa, row.id) else &.{};
        const composer: storage.extras.Composer = if (current) |row| try extras.composer(aa, row.id) else .{};
        const draft_files = if (current) |row| try adjuncts.attachments(aa, extras, .draft, row.id) else &.{};
        const pinned = if (try extras.toolbar(aa)) |bytes|
            panel.ToolOrder.decode(bytes) orelse return error.ReadFailed
        else
            panel.ToolOrder{};
        const total = if (current) |row| st.conversationTokens(row.id) catch null else 0;
        var context: u64 = 0;
        for (entries) |entry| if (entry.chosen and entry.status == .completed) {
            context +|= wire.estimateMessage(entry.input) catch return error.ReadFailed;
            context +|= wire.estimateMessage(entry.output) catch return error.ReadFailed;
        };
        const transcript = try aa.alloc(panel.Entry, entries.len);
        for (transcript, entries) |*out, row| out.* = .{
            .id = row.id,
            .turn = row.turn,
            .input = row.input,
            .output = row.output,
            .model = row.model,
            .effort = row.effort,
            .status = std.meta.stringToEnum(panel.Status, @tagName(row.status)).?,
            .chosen = row.chosen,
            .attachments = try adjuncts.attachments(aa, extras, .turn, row.turn),
            .sources = try adjuncts.sources(aa, extras, row.id),
            .generated = try extras.imageIds(aa, row.id),
            .rounds = try storage.activity.read(st.db, aa, row.id),
        };
        const selected = if (current) |row| row.id else null;
        if (s.snapshot.selected != selected)
            s.draft_tokens = try adjuncts.restoreDraft(&s.view, if (current) |row| row.draft else "");
        if (s.history) |*old| old.deinit();
        s.history = arena;
        s.snapshot.conversations = list;
        s.selected = selected;
        s.snapshot.selected = s.selected;
        s.snapshot.title = if (current) |row| row.title else "新对话";
        s.snapshot.entries = transcript;
        s.choices = .{ .current = if (current) |row| row.choice else null, .default = default };
        s.choices.project(&s.snapshot);
        s.snapshot.recent = recents;
        s.snapshot.context_tokens = context;
        s.snapshot.conversation_tokens = total;
        s.snapshot.toolbar = pinned;
        s.snapshot.web_search = composer.web_search;
        s.snapshot.image_model = composer.image_model;
        s.snapshot.draft_attachments = draft_files;
    }

    pub fn drain(s: *State, data: *store.Data, a: Allocator, wake: ?worker.Wake) void {
        s.receive(data, a);
        if (receiving.receiveMedia(s, data, a)) s.reload(data, a) catch {
            s.notice = "附件已保存，但未能刷新对话。";
        };
        s.thumbnails.drain(s.snapshot);
        // Apply borrowed model choices before a completed refresh replaces the catalog arena.
        defer s.drainModelRefresh(data, a, wake);
        defer s.paste_sequence = null;
        const pending = s.pending;
        s.pending = null;
        const save_draft = s.draft_dirty and !s.view.draft_marked;
        s.draft_dirty = false;
        const intent = pending orelse if (save_draft) .draft_changed else return;
        if (save_draft and pending != null) s.apply(data, a, wake, .draft_changed) catch {
            s.notice = "无法保存对话草稿，请重试。";
            return;
        };
        if (intent == .load_thumbnail) {
            if (s.media_job == null and !s.close_requested)
                s.thumbnails.start(data, a, wake, s.snapshot, intent.load_thumbnail);
            return;
        }
        if (intent == .refresh_models) {
            if (!s.close_requested) catalog_refresh.reload(s, data, a, intent.refresh_models);
            return;
        }
        if (intent == .copy_model_refresh_trace) {
            if (wake != null) if (s.model_refresh.trace) |trace| design.native.clipboard.writeText(&trace);
            return;
        }
        defer {
            const draft = std.mem.trim(u8, s.view.draft.text(), " \r\n\t");
            s.draft_tokens = if (draft.len == 0) 0 else wire.estimateMessage(draft) catch null;
        }
        if (intent == .stop) {
            s.stop();
            return;
        }
        if (intent == .retry_save) {
            if (s.job == null) s.finish(data, a);
            return;
        }
        if (s.media_job != null) return;
        if (s.job != null and intent != .select and intent != .draft_changed) return;
        if (s.run != null and s.job == null) return;
        s.notice = "";
        s.trace = null;
        s.http_status = null;
        s.apply(data, a, wake, intent) catch |err| {
            s.notice = switch (err) {
                error.NoModel => "请选择有效的聊天模型。",
                error.NoEnabledKey => "这条线路的密钥均已停用。",
                error.TransportUnavailable => "对话传输不可用。",
                error.EmptyMessage => "请输入消息或添加附件。",
                error.InvalidBudget => "模型输出上限必须小于上下文窗口，请调整模型设置。",
                error.InputBudgetExceeded => "当前消息和聊天历史的估算用量超过模型输入预算。" ++
                    "请新建对话，或根据服务商规格调整模型上限。",
                error.InputTooLarge => "消息、历史或附件超过请求大小限制。请缩短内容、减少附件或新建对话。",
                error.InvalidChatCredential => "聊天线路的 API 密钥格式无效，请检查是否含空格或换行。",
                error.InvalidEndpoint => "聊天线路地址无效，请检查模型服务中的线路配置。",
                error.InvalidEffort => "该模型不支持所选推理档位。",
                error.WebUnavailable => "当前模型不支持联网搜索。",
                error.SearchUnavailable => "请在搜索设置中配置默认搜索服务及可用密钥。",
                error.ImageUnavailable => "生图配置不可用。请检查生图模型是否启用，以及聊天模型是否支持工具调用。",
                error.VisionRequired => "图片附件需要支持视觉的聊天模型。",
                else => "无法完成对话操作，请检查模型配置或本地存储。",
            };
        };
    }

    fn apply(s: *State, data: *store.Data, a: Allocator, wake: ?worker.Wake, intent: Intent) !void {
        const st = db(data);
        switch (intent) {
            .send => return sending.send(s, data, a, wake, null, null),
            .retry => |id| return sending.send(s, data, a, wake, id, null),
            .retry_with => |next| return sending.send(s, data, a, wake, next.id, next.model),
            .new => {
                const choice = s.snapshot.default_choice orelse s.snapshot.choice;
                s.selected = try st.create(models.storedChoice(choice));
                try s.reload(data, a);
                s.view.draft.focus();
                return;
            },
            .select => |id| {
                try st.extrasStore().selectConversation(id);
                s.selected = id;
                s.loaded = false;
                try s.reload(data, a);
                s.loaded = true;
                return;
            },
            .draft_changed => {
                const text = s.view.draft.text();
                if (s.selected == null and text.len == 0) return;
                const id = try s.ensureConversation(st);
                try st.saveDraft(id, text);
                // Refresh after dispatch so a coalesced intent can still borrow the old snapshot.
                if (s.snapshot.selected != id) s.loaded = false;
                return;
            },
            .delete => |id| {
                try st.delete(id);
                if (s.selected == id) s.selected = null;
            },
            .choose, .set_default => |choice| {
                for (s.snapshot.models) |model| {
                    if (!equal(u8, model.key, choice.model)) continue;
                    if (!models.validEffort(model, choice.effort)) return error.InvalidEffort;
                    const saved: storage.Choice = .{ .model = choice.model, .effort = choice.effort };
                    if (intent == .choose) {
                        if (s.selected) |id| try st.saveChoice(id, saved) else {
                            s.selected = try st.create(saved);
                        }
                    } else try st.saveDefault(saved);
                    break;
                } else return error.NoModel;
            },
            .use_answer => |id| try st.useAnswer(s.selected orelse return error.NotFound, id),
            .delete_answer => |id| try st.deleteAnswer(s.selected orelse return error.NotFound, id),
            .edit_answer => |edit| try st.editAnswer(
                s.selected orelse return error.NotFound,
                edit.id,
                edit.expected,
                edit.replacement,
            ),
            .branch => |id| s.selected = try st.branch(s.selected orelse return error.NotFound, id),
            .duplicate => |id| s.selected = try st.duplicate(id),
            .copy_answer => |id| {
                if (wake == null) return;
                for (s.snapshot.entries) |entry| if (entry.id == id) {
                    return design.native.clipboard.writeText(entry.output);
                };
                return error.NotFound;
            },
            .set_toolbar => |order| {
                var bytes: [4]u8 = undefined;
                for (order.slice(), 0..) |tool, i| bytes[i] = @backingInt(tool);
                try st.extrasStore().saveToolbar(bytes[0..order.len]);
                s.snapshot.toolbar = order;
                return;
            },
            .set_web => |enabled| {
                if (enabled) {
                    const choice = s.snapshot.choice orelse return error.NoModel;
                    for (s.snapshot.models) |model| {
                        if (equal(u8, model.key, choice.model) and model.supports_web) break;
                    } else return error.WebUnavailable;
                }
                try st.extrasStore().saveWebSearch(try s.ensureConversation(st), enabled);
            },
            .set_image => |model| {
                if (model) |key| {
                    for (s.snapshot.image_models) |item| {
                        if (equal(u8, item.key, key)) break;
                    } else return error.ImageUnavailable;
                }
                try st.extrasStore().saveImageModel(try s.ensureConversation(st), model);
            },
            .remove_attachment => |id| try st.extrasStore().removeDraft(s.selected orelse return error.NotFound, id),
            .open_source => |url| {
                if (!adjuncts.sourceAllowed(s.snapshot, url)) return error.InvalidInput;
                if (wake != null and !design.native.shell.openUrl(url)) return error.OpenFailed;
                return;
            },
            .pick_attachment => |kind| {
                if (s.snapshot.draft_attachments.len >= 4) return error.InvalidInput;
                s.media_job = if (s.paste_sequence) |sequence|
                    try Media.startPaste(a, data.io, sequence, wake)
                else
                    try Media.startPick(a, data.io, if (kind == .image) .image else .document, 1024 * 1024, wake);
                return;
            },
            .preview_media => |ref| {
                s.media_job = try receiving.startPreview(data, a, wake, s.snapshot, ref, 1024);
                return;
            },
            .close_preview => return s.clearPreview(),
            .open_settings,
            .stop,
            .retry_save,
            .load_thumbnail,
            .refresh_models,
            .copy_model_refresh_trace,
            => return,
        }
        try s.reload(data, a);
    }

    pub fn ensureConversation(s: *State, st: storage.Store) !i64 {
        if (s.selected) |id| return id;
        const id = try st.create(models.storedChoice(s.snapshot.choice));
        s.selected = id;
        return id;
    }
    pub fn stop(s: *State) void {
        if (s.job) |j| j.cancel.cancel();
    }
    fn receive(s: *State, data: *store.Data, a: Allocator) void {
        const j = s.job orelse return;
        const r = &s.run.?;
        s.consume(data, a, j, r) orelse return;
        receiving.commitImages(s, data, a, j, r.attempt);
        if (!j.ready()) return;
        s.consume(data, a, j, r) orelse return;
        receiving.commitImages(s, data, a, j, r.attempt);
        r.terminal = j.take();
        s.job = null;
        s.finish(data, a);
    }
    fn consume(s: *State, data: *store.Data, a: Allocator, j: *worker.Job, r: *Run) ?void {
        j.consume(a, &r.output) catch {
            r.terminal = j.abort();
            s.job = null;
            r.terminal.?.result = .{ .failure = .response_limit };
            s.finish(data, a);
            return null;
        };
        return {};
    }

    pub fn finish(s: *State, data: *store.Data, a: Allocator) void {
        receiving.finish(s, data, a);
    }

    pub fn shutdown(s: *State, data: *store.Data, a: Allocator) void {
        s.thumbnails.shutdown();
        s.model_refresh.shutdown(data);
        if (s.media_job) |task| task.shutdown();
        s.media_job = null;
        if (s.job) |job| {
            s.stop();
            while (s.job != null and !job.ready()) {
                s.receive(data, a);
                if (s.job == null) break;
                data.io.sleep(.fromMilliseconds(10), .awake) catch |err| {
                    std.log.warn("chat.shutdown.wait: {s}", .{@errorName(err)});
                    break;
                };
            }
            s.receive(data, a);
            if (s.job) |remaining| {
                s.run.?.terminal = remaining.abort();
                s.job = null;
            }
        }
        s.finish(data, a);
        if (s.run) |*run| {
            complete(&run.operation, data, .{ .failed = .storage_write_failed });
            run.output.deinit(a);
            s.run = null;
        }
    }

    fn drainModelRefresh(s: *State, data: *store.Data, a: Allocator, wake: ?worker.Wake) void {
        if (s.close_requested) return;
        if (!s.model_refresh.drain(data, a, if (wake) |w| .{ .context = w.context, .callback = w.callback } else null)) return;
        s.model_catalog_changed = true;
        s.catalog_generation = null;
    }
};

pub fn complete(op: *diagnostics.Operation, data: *store.Data, outcome: diagnostics.Outcome) void {
    op.finish(&data.log, outcome) catch std.log.warn("chat.run.log_failed", .{});
}
