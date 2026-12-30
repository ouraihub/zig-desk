//! Prepare and commit a request before handing its snapshot to the worker.
const std = @import("std");
const store = @import("store");
const panel = @import("zig_kit_ai_ui");
const wire = @import("zig_kit_ai");
const host = @import("controller.zig");
const models = @import("models.zig");
const worker = @import("job.zig");
const adjuncts = @import("adjuncts.zig");
const State = host.State;
const Allocator = std.mem.Allocator;
pub fn send(s: *State, data: *store.Data, a: Allocator, wake: ?worker.Wake, retry: ?i64, replacement: ?[]const u8) !void {
    if (!s.available) return error.TransportUnavailable;
    const st = State.db(data);
    const original = if (retry) |id| blk: {
        for (s.snapshot.entries) |entry| if (entry.id == id) break :blk entry;
        return error.NotFound;
    } else null;
    const choice: panel.Choice = if (replacement) |model|
        .{ .model = model }
    else if (original) |entry|
        .{ .model = entry.model, .effort = entry.effort }
    else
        s.snapshot.choice orelse return error.NoModel;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var saved = try data.models().read(a);
    defer saved.deinit();
    const model = models.find(try models.list(aa, saved, .chat), choice.model) orelse return error.NoModel;
    const input = if (original) |entry| entry.input else std.mem.trim(u8, s.view.draft.text(), " \r\n\t");
    var messages: std.ArrayList(wire.Message) = .empty;
    const retry_turn = if (original) |entry| entry.turn else null;
    const extras = st.extrasStore();
    const web = if (original) |entry| try extras.webSearch(entry.id) else s.snapshot.web_search;
    if (web and !model.display.supports_web) return error.WebUnavailable;
    for (s.snapshot.entries) |entry| {
        if (entry.turn == retry_turn) break;
        if (!entry.chosen or entry.status != .completed) continue;
        const files = try extras.attachments(aa, .turn, entry.turn);
        try messages.append(aa, try adjuncts.message(aa, entry.input, files, model.display.supports_vision));
        try messages.append(aa, .{ .role = .assistant, .text = entry.output });
    }
    const files = if (original) |entry| try extras.attachments(aa, .turn, entry.turn) else if (s.selected) |id| try extras.attachments(aa, .draft, id) else &.{};
    if (input.len == 0 and files.len == 0) return error.EmptyMessage;
    try messages.append(aa, try adjuncts.message(aa, input, files, model.display.supports_vision));
    const target = try model.resolve(saved, s.catalog_generation orelse 0);
    var options = try model.options(target, messages.items, choice.effort);
    options.web_search = web and options.protocol != .openai_chat;
    var lookup: ?worker.Lookup = if (web and !options.web_search)
        try worker.Lookup.init(data, a)
    else
        null;
    defer if (lookup) |*owned| owned.deinit();
    const image_key = if (original) |entry| try extras.imageModel(aa, entry.id) else s.snapshot.image_model;
    var painting: ?worker.Painting = if (image_key) |key| blk: {
        if (target.profile.features.tools == false) return error.ImageUnavailable;
        const image = models.find(try models.list(aa, saved, .image), key) orelse return error.ImageUnavailable;
        break :blk .{
            .url = image.route.base_url,
            .model = image.source.model_id,
            .secret = try credential(data, a, saved, image.route.id),
        };
    } else null;
    defer if (painting) |p| if (p.secret) |key| key.deinit();
    options.generation = painting != null;
    try wire.validate(options);
    const endpoint = target.route.binding.endpoint;
    var secret = switch (endpoint.credential) {
        .enabled => |key| try data.models().openKey(a, .{ .kind = .key, .id = key.id, .parent = endpoint.id }),
        .anonymous => null,
        .missing, .all_disabled => return error.NoEnabledKey,
    };
    defer if (secret) |key| key.deinit();
    if (secret) |key| {
        var authenticated = options;
        authenticated.key = key.borrow();
        // Only the credential differs from the options already validated above.
        wire.validate(authenticated) catch |err| return switch (err) {
            error.InvalidInput => error.InvalidChatCredential,
            else => err,
        };
    }
    var op = try data.log.begin(.chat_run);
    s.trace = op.traceId();
    errdefer host.complete(&op, data, .{ .failed = .storage_write_failed });
    const conversation = try s.ensureConversation(st);
    const attempt = try st.beginConfigured(conversation, retry, input, .{
        .model = choice.model,
        .effort = choice.effort,
    }, .{ .web_search = web, .image_model = image_key });
    s.run = .{ .conversation = conversation, .attempt = attempt, .operation = op };
    // Copy request inputs into worker storage before clearing the composer
    // or replacing the history arena they borrow.
    s.job = worker.Job.start(a, data.io, options, secret, painting, lookup, .{
        .session = @intCast(conversation),
        .run = @intCast(attempt),
        .user = 0,
        .project = 0,
    }, wake) catch {
        s.run.?.terminal = .{ .result = .{ .failure = .worker_start_failed } };
        if (retry == null) s.view.draft.clear();
        s.finish(data, a);
        return;
    };
    secret = null;
    painting = null;
    lookup = null;
    if (retry == null) s.view.draft.clear();
    s.reload(data, a) catch {
        s.loaded = false;
        s.notice = "请求已提交，但未能刷新对话。";
    };
}

fn credential(data: *store.Data, a: Allocator, saved: store.model_catalog.Snapshot, route: []const u8) !?*@import("zig_kit_support").secrets.Secret {
    if (saved.enabledKey(route)) |key|
        return try data.models().openKey(a, .{ .kind = .key, .id = key.id, .parent = route });
    if (saved.primaryKey(route) != null) return error.NoEnabledKey;
    return null;
}
