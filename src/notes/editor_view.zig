//! Native source field. Marked text and the field's undo buffer are not the document.
const std = @import("std");
const ui = @import("zig_kit_design").native.ui;
const note = @import("zig_kit_note");

pub const Editor = struct {
    field: ui.TextBuffer = .{},
    loaded: ?note.Identity = null,
    composing: bool = false,

    pub fn draw(e: *Editor, c: *ui.Context, doc: *note.Document, lines: u16) !void {
        const identity = doc.target().identity;
        if (e.loaded == null or !std.meta.eql(e.loaded.?, identity)) {
            e.field.set(doc.text());
            if (!std.mem.eql(u8, e.field.text(), doc.text())) return error.OutOfMemory;
            const selection = doc.target().selection;
            e.field.want_selection = .{ selection.anchor, selection.caret };
            e.field.focus();
            e.loaded = identity;
            e.composing = false;
        }
        const focused = c.focus == e.field.last_id or e.field.want_focus;
        const ops = c.input.opsFor(e.field.last_id);
        var commit = false;
        var marked = e.composing;
        for (ops) |op| switch (op) {
            .insert => commit = true,
            .set_marked => marked = true,
            else => {},
        };
        if (focused and !marked) {
            const redo = c.undo_op == .redo or c.shortcut(.{ .ctrl = true, .shift = true, .key = 'z' }) or c.shortcut(.{ .ctrl = true, .key = 'y' });
            const undo = c.undo_op == .undo or c.shortcut(.{ .ctrl = true, .key = 'z' });
            if (redo or undo) {
                c.undo_op = .none;
                if (if (redo) doc.redo() else doc.undo()) |_| {
                    e.loaded = null;
                    c.changed = true;
                    return;
                }
            }
        }
        const shift = c.input.shift;
        defer c.input.shift = shift;
        if (focused and (c.input.key == .enter or (ops.len == 1 and ops[0] == .command and ops[0].command == .insert_newline))) {
            if (marked) {
                c.input.key = null;
                if (ops.len == 1 and ops[0] == .command) c.input.ops = &.{};
            } else if (std.mem.indexOf(u8, doc.text(), "\r\n") != null and (ops.len == 0 or (ops.len == 1 and ops[0] == .command))) {
                c.input.key = null;
                c.input.ops_field = 0;
                c.input.ops = &.{.{ .insert = "\r\n" }};
            } else c.input.shift = true;
        }
        const result = ui.textField(c, &e.field, .{
            .label = "Markdown 正文",
            .placeholder = "输入 Markdown…",
            .width = .fill,
            .multiline = true,
            .max_lines = lines,
            .line_height = 23,
            .mono = true,
        });
        const edit = c.edits.getPtr(e.field.last_id) orelse return;
        edit.undo.deinit(c.gpa);
        const was_composing = e.composing;
        const mark = edit.marked;
        e.composing = mark != null;
        if (!result.focused or c.focus != e.field.last_id or (was_composing and !commit and mark == null)) {
            if (was_composing or mark != null) {
                e.loaded = null;
                e.composing = false;
                edit.marked = null;
                c.changed = true;
            }
            return;
        }
        if (mark != null and !commit) return;
        var bytes = e.field.text();
        var selection: note.Selection = .{ .anchor = edit.anchor, .caret = edit.caret };
        errdefer {
            e.loaded = null;
            e.composing = false;
            c.changed = true;
        }
        if (mark) |r| {
            bytes = try std.mem.concat(c.alloc(), u8, &.{ bytes[0..r[0]], bytes[r[1]..] });
            selection = .{ .anchor = r[0], .caret = r[0] };
        }
        if (result.changed) if (note.delta(doc.text(), bytes, selection)) |change| {
            _ = try doc.replace(doc.target(), change.range, change.text, change.selection);
        };
        const anchor = note.position.floor(bytes, selection.anchor);
        const caret = note.position.floor(bytes, selection.caret);
        try doc.select(.{ .anchor = anchor, .caret = caret });
        if (mark == null and (anchor != selection.anchor or caret != selection.caret)) {
            e.field.want_selection = .{ anchor, caret };
            c.changed = true;
        }
    }
};
