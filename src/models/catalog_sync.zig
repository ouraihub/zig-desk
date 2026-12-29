//! Discovered-model writes for the sync picker. Each call commits at once, as LumaDesk's picker.
const std = @import("std");
const sqlite = @import("zig_kit_support").sqlite;
const catalog = @import("catalog.zig");
const metadata = @import("metadata.zig");
const Purpose = catalog.Purpose;
const text = catalog.text;
const validId = catalog.route_url.validId;
const max_id_bytes = catalog.max_id_bytes;
const max_settings_bytes = catalog.settings.max_bytes;
const max_models = @import("zig_kit_ai_settings").contract.max_models;

pub const Synced = struct { id: []const u8, purpose: Purpose };
pub const Error = catalog.ApplyError;

/// Adds or removes discovered models of a route in one transaction. Manual rows are never
/// removed, and existing rows keep their settings. Pass only IDs from the last detection.
pub fn setSynced(db: *const sqlite.Database, endpoint_id: []const u8, models: []const Synced, on: bool) Error!void {
    _ = write(db, endpoint_id, models, on, false) catch |err| switch (err) {
        error.CatalogLimit => unreachable,
        else => |e| return e,
    };
}

/// Adds only missing IDs; reports the count after the transaction has committed.
pub fn addDiscovered(db: *const sqlite.Database, endpoint_id: []const u8, models: []const Synced) (Error || error{CatalogLimit})!usize {
    return write(db, endpoint_id, models, true, true);
}

fn write(db: *const sqlite.Database, endpoint_id: []const u8, models: []const Synced, on: bool, bound: bool) (Error || error{CatalogLimit})!usize {
    if (!validId(endpoint_id, max_id_bytes) or models.len > max_models) return error.InvalidInput;
    for (models) |m| if (!validId(m.id, max_id_bytes)) return error.InvalidInput;
    {
        var rows = try db.query("SELECT 1 FROM endpoints WHERE id=?1", &.{text(endpoint_id)});
        defer rows.deinit();
        if (!try rows.next()) return error.NotFound;
    }
    var added: usize = 0;
    var over_limit = false;
    const Batch = struct {
        endpoint_id: []const u8,
        models: []const Synced,
        on: bool,
        bound: bool,
        added: *usize,
        over_limit: *bool,
    };
    db.transaction(Batch{
        .endpoint_id = endpoint_id,
        .models = models,
        .on = on,
        .bound = bound,
        .added = &added,
        .over_limit = &over_limit,
    }, struct {
        fn apply(d: *const sqlite.Database, batch: Batch) sqlite.Error!void {
            for (batch.models) |m| {
                const ids = [_]sqlite.Value{ text(batch.endpoint_id), text(m.id) };
                if (!batch.on) {
                    _ = try d.execute("DELETE FROM models WHERE endpoint_id=?1 AND model_id=?2 AND manual=0", &ids);
                    continue;
                }
                var buf: [48]u8 = undefined;
                const json = std.fmt.bufPrint(&buf, "{{\"schema\":2,\"model_type\":\"{s}\"}}", .{@tagName(m.purpose)}) catch unreachable;
                const inserted = try d.execute(
                    "INSERT INTO models(endpoint_id,model_id,settings_json,manual,position) " ++
                        "SELECT ?1,?2,?3,0,(SELECT COALESCE(MAX(position),-1)+1 FROM models WHERE endpoint_id=?1) " ++
                        "WHERE NOT EXISTS(SELECT 1 FROM models WHERE endpoint_id=?1 AND model_id=?2)",
                    &.{ ids[0], ids[1], text(json) },
                );
                batch.added.* += @intCast(inserted);
            }
            if (batch.bound and batch.added.* != 0) {
                var rows = try d.query("SELECT COUNT(*) FROM models WHERE endpoint_id=?1", &.{text(batch.endpoint_id)});
                defer rows.deinit();
                if (!try rows.next()) return error.ReadFailed;
                if (try rows.integer(0) > max_models) {
                    batch.over_limit.* = true;
                    return error.WriteFailed;
                }
            }
        }
    }.apply) catch |err| {
        if (over_limit and err == error.WriteFailed) return error.CatalogLimit;
        return err;
    };
    return added;
}

/// Removes saved models of a route in one transaction, manual ones too (LumaDesk `edit_models`).
/// A preferred model that goes is cleared first.
pub fn removeModels(db: *const sqlite.Database, endpoint_id: []const u8, ids: []const []const u8) Error!void {
    if (!validId(endpoint_id, max_id_bytes) or ids.len > max_models) return error.InvalidInput;
    for (ids) |id| if (!validId(id, max_id_bytes)) return error.InvalidInput;
    const Batch = struct { endpoint_id: []const u8, ids: []const []const u8 };
    try db.transaction(Batch{ .endpoint_id = endpoint_id, .ids = ids }, struct {
        fn apply(d: *const sqlite.Database, batch: Batch) sqlite.Error!void {
            for (batch.ids) |id| {
                const values = [_]sqlite.Value{ text(id), text(batch.endpoint_id) };
                _ = try d.execute("UPDATE endpoints SET preferred_model_id=NULL WHERE id=?2 AND preferred_model_id=?1", &values);
                _ = try d.execute("DELETE FROM models WHERE model_id=?1 AND endpoint_id=?2", &values);
            }
        }
    }.apply);
}

/// Changes one saved model's type and keeps its other settings. A non-chat type drops the
/// chat-only reasoning, tools and pricing, as LumaDesk's sync type menu does.
pub fn setPurpose(db: *const sqlite.Database, a: std.mem.Allocator, endpoint_id: []const u8, model_id: []const u8, purpose: Purpose) Error!void {
    if (!validId(endpoint_id, max_id_bytes) or !validId(model_id, max_id_bytes)) return error.InvalidInput;
    const ids = [_]sqlite.Value{ text(model_id), text(endpoint_id) };
    const json = blk: {
        var rows = try db.query("SELECT settings_json FROM models WHERE model_id=?1 AND endpoint_id=?2", &ids);
        defer rows.deinit();
        if (!try rows.next()) return error.NotFound;
        break :blk try metadata.withPurpose(a, (try rows.text(0)) orelse "{}", purpose);
    };
    defer a.free(json);
    if (json.len > max_settings_bytes) return error.InvalidInput;
    if (try db.execute("UPDATE models SET settings_json=?3 WHERE model_id=?1 AND endpoint_id=?2", &.{ ids[0], ids[1], text(json) }) != 1)
        return error.NotFound;
}
