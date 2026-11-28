//! Uncommitted catalog form and its write-only password buffer.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const catalog = @import("store").model_catalog;
const Form = @import("model_form.zig").Form;

pub const Draft = struct {
    kind: catalog.Kind,
    existing: bool,
    id: ui.TextBuffer = .{},
    name: ui.TextBuffer = .{},
    secondary: ui.TextBuffer = .{},
    secret: ui.TextBuffer = .{},
    secret_required: bool = false,
    protocol: catalog.Protocol,
    fields: Form = .{},

    pub const Start = struct {
        kind: catalog.Kind,
        id: ?[]const u8 = null,
        name: []const u8 = "",
        secondary: []const u8 = "",
        protocol: catalog.Protocol = .openai_chat,
        json: ?[]const u8 = null,
    };

    pub fn init(options: Start, a: std.mem.Allocator) !Draft {
        var d: Draft = .{
            .kind = options.kind,
            .existing = options.id != null,
            .protocol = options.protocol,
        };
        errdefer d.deinit();
        try set(&d.id, options.id orelse "");
        try set(&d.name, options.name);
        try set(&d.secondary, options.secondary);
        if (options.json) |json| try d.fields.load(a, json);
        if (d.kind == .key or (d.kind == .provider and !d.existing)) {
            try d.secret.buf.ensureTotalCapacityPrecise(std.heap.c_allocator, catalog.max_secret_bytes);
        }
        return d;
    }

    pub fn deinit(d: *Draft) void {
        d.id.deinit();
        d.name.deinit();
        d.secondary.deinit();
        d.clearSecret();
        d.secret.deinit();
        d.fields.deinit();
    }

    pub fn clearSecret(d: *Draft) void {
        std.crypto.secureZero(u8, d.secret.buf.allocatedSlice());
        d.secret.clear();
    }

    pub fn keyText(d: *const Draft) []const u8 {
        return std.mem.trim(u8, d.secret.text(), " \t\r\n");
    }
    pub fn password(d: *Draft, c: *ui.Context, options: ui.TextFieldOptions) ui.TextFieldResult {
        // Keep the allocation fixed while it holds plaintext.
        const chars = c.input.chars;
        const ops = c.input.ops;
        var incoming = chars.len;
        for (ops) |op| incoming +|= switch (op) {
            .insert => |text| text.len,
            .set_marked => |part| part.text.len,
            else => 0,
        };
        const too_long = incoming > catalog.max_secret_bytes - d.secret.text().len;
        if (too_long) {
            c.input.chars = "";
            c.input.ops = &.{};
        }
        var opts = options;
        opts.password = true;
        ui.key(c, "model-secret");
        const result = ui.textField(c, &d.secret, opts);
        c.input.chars = chars;
        c.input.ops = ops;
        if (c.focused_text) |*focused| {
            if (focused.id == d.secret.last_id) {
                if (focused.text.ptr != d.secret.text().ptr)
                    std.crypto.secureZero(u8, @constCast(focused.text));
                // Windows needs the caret geometry, not the password bytes.
                focused.text = "";
                focused.caret = 0;
                focused.anchor = 0;
                focused.marked = null;
            }
        }
        if (c.edits.getPtr(d.secret.last_id)) |state| {
            // The pinned widget masks display and accessibility but records undo by default.
            std.crypto.secureZero(u8, std.mem.asBytes(&state.undo));
        }
        const storage = d.secret.buf.allocatedSlice();
        std.crypto.secureZero(u8, storage[d.secret.text().len..]);
        return if (too_long) .{ .focused = result.focused } else result;
    }
};

pub fn field(c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8, password: bool) void {
    ui.text(c, label, design.tokens.text.metadata);
    ui.key(c, label);
    _ = ui.textField(c, buffer, .{ .placeholder = label, .width = .fill, .password = password });
}

fn set(buffer: *ui.TextBuffer, text: []const u8) error{OutOfMemory}!void {
    if (buffer.insert(0, text) != text.len) return error.OutOfMemory;
}
