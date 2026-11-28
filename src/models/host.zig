//! Main-thread catalog actions and the sole owner of catalog diagnostics.
const std = @import("std");
const diagnostics = @import("zig_kit_support").diagnostics;
const store = @import("store");
const native = @import("zig_kit_design").native;
const Editor = @import("editor.zig").Editor;
const creation = store.model_catalog.creation;
const provider_image = @import("provider_image.zig");
const clipboard = @import("../platform/windows/credential_clipboard.zig");

pub const Host = struct {
    data: *store.Data,
    allocator: std.mem.Allocator,
    detection_wake: ?@import("detection_job.zig").Wake = null,

    pub fn deinit(h: Host, e: *Editor) void {
        e.detection.drain(&h.data.log, true);
        e.deinit(h.allocator);
    }

    pub fn drain(h: Host, e: *Editor, visible: bool) void {
        if (e.pending) |intent| {
            e.pending = null;
            if (visible or intent != .detect) h.run(e, intent);
        }
        if (!visible) e.leave(h.allocator);
        const waiting = e.detection.job != null;
        e.detection.drain(&h.data.log, false);
        if (waiting and e.detection.job == null and e.sync_after_detect) {
            e.sync_after_detect = false;
            const line = e.activeRoute() orelse return;
            e.openSync(h.allocator, line.id) catch {
                e.problem = .{ .code = .memory };
            };
        }
    }

    pub fn run(h: Host, editor: *Editor, intent: Editor.Intent) void {
        editor.problem = null;
        if (editor.key_dialog) |*state| state.copied = false;
        editor.view.key_copied = false;
        editor.view.hideKey();
        switch (intent) {
            .reload => return h.reload(editor),
            .open_key_site => |url| {
                if (!native.shell.openUrl(url)) editor.problem = .{ .code = .open_link };
                return;
            },
            .copy_text => |text| return native.clipboard.writeText(text),
            .copy_key => |ref| return h.readKey(editor, ref, .copy),
            .reveal_key => |ref| return h.readKey(editor, ref, .reveal),
            .sync => |id| {
                h.run(editor, .{ .detect = id });
                editor.sync_after_detect = editor.detection.job != null;
                return;
            },
            .sync_toggle => |i| return h.syncWrite(editor, .{ .toggle = i }),
            .sync_bulk => |on| return h.syncWrite(editor, .{ .bulk = on }),
            .sync_type => |t| return h.syncWrite(editor, .{ .kind = t }),
            .close_sync => return editor.closeSync(),
            .remove_models => |target| return h.removeModels(editor, target),
            .cancel_detection => {
                editor.sync_after_detect = false;
                return editor.detection.cancel();
            },
            .detect => |id| {
                const line = editor.activeRoute() orelse return;
                if (!editor.detection.available or editor.hasDialog() or editor.draft != null or
                    !std.mem.eql(u8, id, line.id)) return;
                if (editor.view.first_key) |*key| if (key.keyText().len != 0) return;
                editor.detection.start(h.data, h.allocator, line, h.detection_wake);
                if (editor.detection.job == null and editor.detection.notice == null)
                    editor.problem = .{ .code = .queue };
                return;
            },
            else => {},
        }
        var op = h.data.log.begin(.model_catalog_write) catch {
            editor.clearSecret();
            editor.problem = .{ .code = .write };
            return;
        };
        const trace = op.traceId();
        if (intent == .create_provider) return h.createProvider(editor, &op);
        defer if (intent == .save) editor.clearSecret();
        const change: store.model_catalog.Mutation = switch (intent) {
            .save => editor.mutation(h.allocator) catch |err| {
                fail(h.data, editor, &op, err);
                return;
            },
            .toggle => |toggle| toggle,
            .delete => |ref| store.model_catalog.Mutation{ .delete = ref },
            .save_first_key => |endpoint_id| blk: {
                const active = editor.activeRoute();
                if (active == null or !std.mem.eql(u8, active.?.id, endpoint_id)) {
                    fail(h.data, editor, &op, error.NotFound);
                    return;
                }
                const key = if (editor.view.first_key) |*draft| draft else {
                    fail(h.data, editor, &op, error.InvalidInput);
                    return;
                };
                break :blk .{ .key = .{ .id = null, .endpoint_id = endpoint_id, .label = "", .secret = key.keyText() } };
            },
            else => unreachable,
        };
        defer if (intent == .save and change == .model) h.allocator.free(change.model.settings_json);
        h.data.models().apply(h.allocator, change) catch |err| {
            if (err == error.RollbackFailed) {
                editor.invalidate(h.allocator);
                editor.problem = .{ .code = .uncertain, .trace = trace };
                finish(h.data, &op, .{ .failed = .storage_write_failed });
            } else {
                fail(h.data, editor, &op, err);
            }
            return;
        };
        finish(h.data, &op, .completed);
        if (editor.route_dialog != null and (intent == .save or intent == .delete)) {
            editor.dismissRouteDialog();
        } else if (intent == .save and editor.model_dialog != null) {
            editor.dismissModel();
        } else if (intent == .save) editor.closeDraft();
        if (intent == .save_first_key) editor.view.clearKey();
        h.reload(editor);
        // Inserts append to the provider's ordered routes; select only after reloading the commit.
        if (change == .endpoint and change.endpoint.id == null) {
            const snapshot = editor.snapshot orelse return;
            const provider = editor.selectedProvider(snapshot) orelse return;
            var i = snapshot.endpoints.len;
            while (i > 0) {
                i -= 1;
                const endpoint = snapshot.endpoints[i];
                if (!std.mem.eql(u8, endpoint.provider_id, provider.id)) continue;
                editor.select(h.allocator, .endpoint, endpoint.id);
                break;
            }
        }
    }

    fn readKey(h: Host, editor: *Editor, ref: store.model_catalog.Ref, action: enum { copy, reveal }) void {
        const problem: Editor.Code = if (action == .copy) .copy_failed else .reveal_failed;
        var op = h.data.log.begin(.credential_open) catch {
            editor.problem = .{ .code = problem };
            return;
        };
        const line = editor.activeRoute();
        if (line == null or !std.mem.eql(u8, line.?.id, ref.parent) or
            (action == .reveal and (editor.hasDialog() or !isPrimaryKey(editor, ref))))
        {
            editor.problem = .{ .code = problem, .trace = op.traceId() };
            finish(h.data, &op, .{ .failed = .catalog_item_missing });
            return;
        }
        const secret = h.data.models().openKey(h.allocator, ref) catch |err| {
            editor.problem = .{ .code = problem, .trace = op.traceId() };
            const code: diagnostics.Code = switch (err) {
                error.NotFound => .catalog_item_missing,
                error.InvalidInput => .invalid_catalog_input,
                error.SecretUnavailable, error.Unsupported => .secret_unavailable,
                else => .storage_read_failed,
            };
            finish(h.data, &op, .{ .failed = code });
            return;
        };
        if (action == .reveal) {
            editor.view.revealed_key = secret;
            finish(h.data, &op, .completed);
            return;
        }
        defer secret.deinit();
        clipboard.write(secret.borrow()) catch {
            editor.problem = .{ .code = .copy_failed, .trace = op.traceId() };
            finish(h.data, &op, .{ .failed = .clipboard_unavailable });
            return;
        };
        if (editor.key_dialog) |*state| state.copied = true else editor.view.key_copied = true;
        finish(h.data, &op, .completed);
    }

    fn isPrimaryKey(editor: *const Editor, ref: store.model_catalog.Ref) bool {
        const snapshot = editor.snapshot orelse return false;
        const primary = snapshot.primaryKey(ref.parent) orelse return false;
        return std.mem.eql(u8, primary.id, ref.id);
    }

    fn createProvider(h: Host, editor: *Editor, op: *diagnostics.Operation) void {
        const state = if (editor.provider_dialog) |*s| s else return fail(h.data, editor, op, error.InvalidInput);
        const draft = if (editor.draft) |*d| d else return fail(h.data, editor, op, error.InvalidInput);
        const id = creation.create(h.data.models(), h.allocator, state.form(draft)) catch |err| {
            if (err == error.RollbackFailed) {
                const trace = op.traceId();
                editor.invalidate(h.allocator);
                editor.problem = .{ .code = .uncertain, .trace = trace };
                finish(h.data, op, .{ .failed = .storage_write_failed });
            } else {
                fail(h.data, editor, op, err);
            }
            return;
        };
        finish(h.data, op, .completed);
        editor.dismissProvider();
        editor.view.provider_query.clear();
        h.reload(editor);
        if (editor.snapshot != null) editor.select(h.allocator, .provider, &id);
    }

    fn pickImage(h: Host, editor: *Editor) void {
        const state = if (editor.provider_dialog) |*s| s else return;
        // The native chooser pumps messages; keep the modal and its draft alive.
        editor.pending = .pick_provider_image;
        defer editor.pending = null;
        const bytes = provider_image.pick(h.data.io, h.allocator) catch {
            editor.problem = .{ .code = .avatar_image };
            return;
        };
        if (bytes) |image| state.setAvatar(.{ .image = image });
    }

    /// Deletes one model or a list group at once, then reloads. IDs borrow the current snapshot.
    fn removeModels(h: Host, editor: *Editor, target: @FieldType(Editor.Intent, "remove_models")) void {
        const snapshot = editor.snapshot orelse return;
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(h.allocator);
        for (snapshot.models) |m| {
            if (!std.mem.eql(u8, m.endpoint_id, target.endpoint_id)) continue;
            const hit = if (target.group) |g|
                std.mem.eql(u8, @import("model_list.zig").groupOf(m), g)
            else
                std.mem.eql(u8, m.model_id, target.model_id);
            if (hit) ids.append(h.allocator, m.model_id) catch {
                editor.problem = .{ .code = .memory };
                return;
            };
        }
        if (ids.items.len == 0) return;
        var op = h.data.log.begin(.model_catalog_write) catch {
            editor.problem = .{ .code = .write };
            return;
        };
        h.data.models().removeModels(target.endpoint_id, ids.items) catch |err| {
            if (err == error.RollbackFailed) {
                editor.invalidate(h.allocator);
                editor.problem = .{ .code = .uncertain, .trace = op.traceId() };
                finish(h.data, &op, .{ .failed = .storage_write_failed });
            } else fail(h.data, editor, &op, err);
            return;
        };
        finish(h.data, &op, .completed);
        h.reload(editor);
    }

    const SyncWrite = union(enum) { toggle: usize, bulk: bool, kind: @FieldType(Editor.Intent, "sync_type") };

    /// One picker action, committed at once; the open picker reads selection from the reload.
    fn syncWrite(h: Host, editor: *Editor, write: SyncWrite) void {
        const state = if (editor.sync_dialog) |*s| s else return;
        const rows = @import("sync_rows.zig");
        if (write == .kind) {
            const k = write.kind;
            if (k.index >= state.ids.len) return;
            // An unselected model keeps its type in the picker until it is added.
            if (rows.savedModel(editor.snapshot, state.endpoint_id, state.ids[k.index]) == null) {
                state.types[k.index] = k.purpose;
                return;
            }
        }
        var op = h.data.log.begin(.model_catalog_write) catch {
            editor.problem = .{ .code = .write };
            return;
        };
        const models = h.data.models();
        const result: anyerror!void = switch (write) {
            .toggle => |i| blk: {
                if (i >= state.ids.len) break :blk error.InvalidInput;
                const saved = rows.savedModel(editor.snapshot, state.endpoint_id, state.ids[i]);
                if (saved != null and saved.?.manual) break :blk error.InvalidInput;
                const one = [_]store.model_catalog.Catalog.Synced{.{ .id = state.ids[i], .purpose = state.types[i] }};
                break :blk models.setSynced(state.endpoint_id, &one, saved == null);
            },
            .bulk => |on| blk: {
                var shown: std.ArrayList(store.model_catalog.Catalog.Synced) = .empty;
                defer shown.deinit(h.allocator);
                for (state.ids, state.types, 0..) |id, kind, i| if (state.shown(i)) {
                    shown.append(h.allocator, .{ .id = id, .purpose = kind }) catch break :blk error.OutOfMemory;
                };
                break :blk models.setSynced(state.endpoint_id, shown.items, on);
            },
            .kind => |k| blk: {
                models.setPurpose(h.allocator, state.endpoint_id, state.ids[k.index], k.purpose) catch |err| break :blk err;
                state.types[k.index] = k.purpose;
            },
        };
        result catch |err| {
            if (err == error.RollbackFailed) {
                editor.invalidate(h.allocator);
                editor.problem = .{ .code = .uncertain, .trace = op.traceId() };
                finish(h.data, &op, .{ .failed = .storage_write_failed });
            } else fail(h.data, editor, &op, err);
            return;
        };
        finish(h.data, &op, .completed);
        h.reload(editor);
    }

    fn reload(h: Host, editor: *Editor) void {
        var op = h.data.log.begin(.model_catalog_read) catch {
            editor.invalidate(h.allocator);
            editor.problem = .{ .code = .read };
            return;
        };
        const snapshot = h.data.models().read(h.allocator) catch {
            // If a write just committed, never present the stale list as authoritative.
            editor.invalidate(h.allocator);
            editor.problem = .{ .code = .read, .trace = op.traceId() };
            finish(h.data, &op, .{ .failed = .storage_read_failed });
            return;
        };
        editor.replace(snapshot, h.allocator);
        finish(h.data, &op, .completed);
    }
};

fn finish(data: *store.Data, op: *diagnostics.Operation, outcome: diagnostics.Outcome) void {
    op.finish(&data.log, outcome) catch std.log.warn("settings.models.log_failed", .{});
}

fn fail(data: *store.Data, editor: *Editor, op: *diagnostics.Operation, err: anyerror) void {
    const code: Editor.Code, const log_code: diagnostics.Code = switch (err) {
        error.InvalidInput => .{ .input, .invalid_catalog_input },
        error.NotFound => .{ .missing, .catalog_item_missing },
        error.DuplicateModel => .{ .duplicate, .duplicate_model },
        error.PresetProtected => .{ .preset_protected, .preset_protected },
        error.SecretUnavailable => .{ .credential, .secret_unavailable },
        error.OutOfMemory => .{ .memory, .storage_write_failed },
        else => .{ .write, .storage_write_failed },
    };
    editor.problem = .{ .code = code, .trace = op.traceId() };
    finish(data, op, .{ .failed = log_code });
}
