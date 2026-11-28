//! Sections of the model dialog, after LumaDesk `model_editor/view/{classification,limits}.rs`
//! and `pricing.rs`. Reference values are shown read-only and are not saved until adopted.
const std = @import("std");
const design = @import("zig_kit_design");
const ui = design.native.ui;
const kit = design.native.kit;
const Roles = design.theme.Roles;
const space = design.tokens.space;
const route = @import("route_dialog.zig");
const chips = @import("model_chips.zig");
const compact = @import("controls.zig").compact;
const ms = @import("store").model_catalog.settings;
const form = @import("model_form.zig");
const Form = form.Form;
const Icon = chips.Icon;

const Kind = struct { purpose: ms.Purpose, title: []const u8, icon: Icon };
const main_types = [_]Kind{
    .{ .purpose = .chat, .title = "聊天", .icon = .type },
    .{ .purpose = .image, .title = "图片", .icon = .image },
    .{ .purpose = .embedding, .title = "向量", .icon = .boxes },
    .{ .purpose = .rerank, .title = "重排", .icon = .arrow_up_down },
};
const other_types = [_]Kind{
    .{ .purpose = .video, .title = "视频", .icon = .video },
    .{ .purpose = .tts, .title = "语音合成", .icon = .volume_2 },
    .{ .purpose = .stt, .title = "语音识别", .icon = .mic },
    .{ .purpose = .unknown, .title = "未知", .icon = .circle_question_mark },
};

/// LumaDesk `purpose_select`: 对话 / 图像生成, with a line about the current type.
pub fn purpose(c: *ui.Context, r: Roles, f: *Form, busy: bool) ?ui.Interaction {
    const group = route.fieldGroup(c, r, "用途");
    defer group.end();
    const shown = switch (f.s.model_type) {
        .chat => "对话",
        .image => "图像生成",
        else => "请选择",
    };
    ui.key(c, "model-purpose");
    const node: u32 = @intCast(c.nodes.items.len);
    const pick = compact(c, shown, "用途", .{
        .full_width = true,
        .icon_after = "chevron.down",
        .disabled = busy,
        .selected = f.purpose_open,
    });
    c.node(node).style.justify = .space_between;
    c.node(node).style.background = r.workspace_bg;
    c.node(node).style.radius = 4;
    c.node(node).style.shadow = null;
    if (pick.clicked) f.purpose_open = !f.purpose_open;
    chips.note(c, r, switch (f.s.model_type) {
        .chat => "文本对话、推理和工具调用。",
        .image => "根据文字描述生成图像。图像编辑尚未接入。",
        else => "当前为其他模型类型；可在下方模型类型中调整。",
    });
    return pick;
}

pub fn purposeList(c: *ui.Context, f: *Form, pick: ui.Interaction) void {
    if (!f.purpose_open) return;
    if (route.escape(c)) {
        f.purpose_open = false;
        c.focus = pick.id;
        c.changed = true;
        return;
    }
    const anchor = pick.rect orelse return;
    const popup = kit.popover(c, "model-purpose-list", &f.purpose_open, anchor, .{
        .width = anchor.w,
        .padding = space.xxs,
    }) orelse return;
    defer popup.end();
    if (!f.purpose_open) return;
    for ([_]struct { ms.Purpose, []const u8 }{ .{ .chat, "对话" }, .{ .image, "图像生成" } }) |option| {
        ui.key(c, option[1]);
        if (compact(c, option[1], "", .{ .variant = .ghost, .full_width = true, .selected = f.s.model_type == option[0] }).clicked) {
            f.setType(option[0]);
            f.purpose_open = false;
            c.focus = pick.id;
            c.changed = true;
        }
    }
}

pub fn classification(c: *ui.Context, r: Roles, f: *Form, id: []const u8, protocol: ms.Protocol, avail: f32) void {
    const sec = chips.section(c);
    defer sec.end();
    chips.groupLabel(c, r, "模型类型");
    const kind = f.s.model_type;
    const show_others = f.other_types or for (other_types) |t| {
        if (t.purpose == kind) break true;
    } else false;
    {
        var flow = chips.Flow.begin(c, "types", avail);
        defer flow.end();
        for (main_types) |t| typeChip(&flow, r, f, t);
        if (flow.chip(r, "other-types", if (show_others) "收起其他类型" else "其他类型", .{
            .on = show_others,
            .icon = if (show_others) .chevron_up else .chevron_down,
        })) f.other_types = !show_others;
    }
    if (show_others) {
        var flow = chips.Flow.begin(c, "other", avail);
        defer flow.end();
        for (other_types) |t| typeChip(&flow, r, f, t);
    }
    if (kind == .chat) {
        chips.groupLabel(c, r, "模型能力");
        const reasoning = f.s.reasoning(id, protocol);
        const tools = f.s.tools(id);
        {
            var flow = chips.Flow.begin(c, "capabilities", avail);
            defer flow.end();
            if (flow.chip(r, "reasoning", "推理", .{
                .label = "推理能力",
                .icon = .brain,
                .on = reasoning,
                .tooltip = "声明模型是否支持推理；不设置当前请求的强度",
            })) f.s.reasoning_override = !reasoning;
            if (flow.chip(r, "tools", "工具调用", .{ .icon = .wrench, .on = tools })) f.s.supports_tools = !tools;
        }
        chips.note(c, r, if (f.s.supports_tools) |on|
            (if (on) "工具调用：自定义启用" else "工具调用：自定义停用")
        else if (tools) "工具调用：自动识别为支持，可点击覆盖" else "工具调用：尚未声明，可点击设置");
        if (reasoning) {
            chips.groupLabel(c, r, "推理强度");
            const declared = f.s.efforts(id, protocol);
            var flow = chips.Flow.begin(c, "efforts", avail);
            for (ms.offered) |level| {
                const name = effortLabel(level);
                if (flow.chip(r, @tagName(level), name, .{
                    .label = c.print("推理强度：{s}", .{name}),
                    .on = declared.contains(level),
                })) f.toggleEffort(id, protocol, level);
            }
            flow.end();
            chips.note(c, r, "勾选线路接受的档位，聊天时从中选择；未选档位时不发送推理参数。");
        }
    }
    chips.groupLabel(c, r, "输入模态");
    {
        const vision = f.s.vision(id);
        const audio = f.s.supports_audio orelse false;
        const video = f.s.supports_video orelse false;
        var flow = chips.Flow.begin(c, "modalities", avail);
        defer flow.end();
        if (flow.chip(r, "vision", "视觉输入", .{ .icon = .eye, .on = vision })) f.s.supports_vision = !vision;
        if (flow.chip(r, "audio", "音频输入", .{ .icon = .ear, .on = audio })) f.s.supports_audio = !audio;
        if (flow.chip(r, "video", "视频输入", .{ .icon = .video, .on = video })) f.s.supports_video = !video;
    }
    chips.note(c, r, "点击修改能力声明，保存后生效。音频／视频上传尚未接入。");
}

fn typeChip(flow: *chips.Flow, r: Roles, f: *Form, t: Kind) void {
    if (flow.chip(r, @tagName(t.purpose), t.title, .{
        .label = flow.c.print("模型类型：{s}", .{t.title}),
        .icon = t.icon,
        .on = f.s.model_type == t.purpose,
    })) f.setType(t.purpose);
}

pub fn effortLabel(level: ms.Effort) []const u8 {
    return switch (level) {
        .none => "关闭",
        .auto => "自动",
        .minimal => "最低",
        .low => "低",
        .medium => "中",
        .high => "高",
        .xhigh => "极高",
        .max => "最高",
    };
}

const Preset = struct { []const u8, u32 };
const limit_rows = [_]struct { which: form.Limit, title: []const u8, hint: []const u8, presets: []const Preset }{
    .{ .which = .context, .title = "上下文窗口", .hint = "自动使用来源参考或默认容量", .presets = &.{
        .{ "128K", 128000 }, .{ "200K", 200000 }, .{ "256K", 262144 },
        .{ "400K", 400000 }, .{ "512K", 524288 }, .{ "1M", 1000000 },
    } },
    .{ .which = .input, .title = "最大输入 Token", .hint = "留空不单独限制输入", .presets = &.{
        .{ "128K", 128000 }, .{ "200K", 200000 }, .{ "256K", 256000 }, .{ "512K", 512000 }, .{ "1M", 1000000 },
    } },
    .{ .which = .output, .title = "最大输出 Token", .hint = "留空使用默认输出预算", .presets = &.{
        .{ "16K", 16384 }, .{ "32K", 32768 }, .{ "64K", 65536 }, .{ "128K", 128000 }, .{ "256K", 256000 },
    } },
};

pub fn limits(c: *ui.Context, r: Roles, f: *Form, id: []const u8, avail: f32, busy: bool) void {
    const sec = chips.section(c);
    defer sec.end();
    chips.groupLabel(c, r, "Token 容量与限制");
    const ref = ms.reference.resolve(id);
    const output_limit = (form.count(f.limit(.output).text()) catch null) orelse ms.default_output;
    for (limit_rows) |row| {
        ui.key(c, @tagName(row.which));
        const group = route.fieldGroup(c, r, row.title);
        defer group.end();
        const buffer = f.limit(row.which);
        const value = form.count(buffer.text()) catch null;
        {
            var flow = chips.Flow.begin(c, "presets", avail);
            defer flow.end();
            for (row.presets) |p| {
                if (flow.chip(r, p[0], p[0], .{
                    .label = c.print("{s}：{s}（{d} Token）", .{ row.title, p[0], p[1] }),
                    .on = value == p[1],
                    .disabled = busy,
                })) form.putNumber(buffer, p[1]) catch {};
            }
            if (flow.chip(r, "clear", "自动", .{ .label = c.print("清空{s}覆盖，恢复自动", .{row.title}), .disabled = busy }))
                buffer.clear();
        }
        field(c, r, row.title, row.hint, buffer, busy);
        if (value) |n|
            chips.note(c, r, c.print("自定义覆盖 {d} Token · 清空恢复自动", .{n}))
        else
            chips.note(c, r, "自动 · 未保存覆盖值");
        const model = ref orelse null;
        chips.note(c, r, switch (row.which) {
            .context => if (model) |m| if (m.context_window) |n| c.print("来源参考 {d} Token", .{n}) else null else null,
            .input => "无独立来源参考 · 留空不单独限制输入，仍受上下文窗口约束",
            .output => if (model) |m| if (m.max_output) |n|
                c.print("来源标注上限 {d} Token（仅参考）；自动请求预算 {d} Token", .{ n, output_limit })
            else
                null else null,
        } orelse switch (row.which) {
            .context => c.print("无来源参考 · 默认 {d} Token", .{ms.default_context}),
            else => c.print("无来源参考 · 默认请求预算 {d} Token", .{output_limit}),
        });
    }
}

pub fn pricing(c: *ui.Context, r: Roles, f: *Form, id: []const u8, avail: f32, busy: bool) error{OutOfMemory}!void {
    const sec = chips.section(c);
    defer sec.end();
    chips.groupLabel(c, r, "价格 · 每百万 Token");
    if (f.s.pricing) |*p| {
        chips.note(c, r, "已设置自定义价格；清除后恢复来源参考。");
        chips.groupLabel(c, r, "币种");
        {
            var flow = chips.Flow.begin(c, "currency", avail);
            defer flow.end();
            for ([_]ms.Currency{ .USD, .CNY }) |cur| {
                if (flow.chip(r, @tagName(cur), @tagName(cur), .{
                    .label = c.print("价格币种 {s}", .{@tagName(cur)}),
                    .on = p.currency == cur,
                    .disabled = busy,
                })) p.currency = cur;
            }
        }
        var removed: ?usize = null;
        for (0..p.len) |i| {
            ui.key(c, c.print("tier-{d}", .{i}));
            const box = ui.div(c).column().wFull().gap(space.xs).pt(space.sm);
            defer box.end();
            _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = r.border_muted }, .none, null);
            chips.groupLabel(c, r, c.print("第 {d} 档", .{i + 1}));
            const names = [_]struct { form.TierField, []const u8 }{
                .{ .start, "起点（输入 Token）" },
                .{ .input, "输入价格" },
                .{ .output, "输出价格" },
                .{ .read, "缓存读取（留空同输入）" },
                .{ .write, "缓存写入（留空同输入）" },
            };
            for (names) |n| {
                const group = route.fieldGroup(c, r, n[1]);
                defer group.end();
                const title = c.print("第 {d} 档 · {s}", .{ i + 1, n[1] });
                field(c, r, title, "", f.tier(i, n[0]), busy or (i == 0 and n[0] == .start));
            }
            const actions = ui.div(c).row().wFull().justifyEnd();
            defer actions.end();
            if (chips.chip(c, r, "remove", "删除此档", .{
                .label = c.print("删除第 {d} 价格档", .{i + 1}),
                .danger = true,
                .disabled = busy,
            })) removed = i;
        }
        if (removed) |i| return f.removeTier(i);
        var flow = chips.Flow.begin(c, "price-actions", avail);
        defer flow.end();
        if (flow.chip(r, "add-tier", "添加价格档", .{ .disabled = busy or f.nextStart() == null }))
            try f.addTier();
        if (flow.chip(r, "clear-price", "恢复自动参考价格", .{ .disabled = busy })) f.clearPricing();
        return;
    }
    const source = if (ms.reference.resolve(id)) |m| m.pricing else null;
    if (source) |p| {
        chips.note(c, r, "来源参考 · 公开标价，仅用于估算，不代表服务商实际账单。未保存为覆盖值。");
        for (p.tiers, 0..) |t, i| {
            ui.text(c, c.print("第 {d} 档 · ≥ {d} 输入 Token\n输入 {d} · 输出 {d} {s} / 百万\n缓存读取 {s} · 写入 {s}", .{
                i + 1,                   t.min_input_tokens,       t.input, t.output, p.currency,
                amount(c, t.cache_read), amount(c, t.cache_write),
            }), .{ .size = 12, .color = r.text_muted, .wrap = true });
        }
    } else chips.note(c, r, "暂无可用来源价格；可设置自定义估算价格。");
    if (chips.chip(c, r, "add-price", "设置自定义价格", .{ .disabled = busy })) try f.customPricing(id);
}

fn amount(c: *ui.Context, value: ?f64) []const u8 {
    return if (value) |n| c.print("{d}", .{n}) else "同输入";
}

fn field(c: *ui.Context, r: Roles, title: []const u8, hint: []const u8, buffer: *ui.TextBuffer, readonly: bool) void {
    const box = route.surface(c, r);
    defer box.end();
    ui.key(c, title);
    if (readonly) {
        ui.text(c, buffer.text(), .{ .size = 12, .color = r.text_muted });
        ui.access.describe(c, box.index, .{ .role = .static_text, .label = title, .value = buffer.text() });
        return;
    }
    const node: u32 = @intCast(c.nodes.items.len);
    const result = ui.textField(c, buffer, .{ .placeholder = hint, .bare = true, .width = .fill, .size = 12 });
    for (c.a11y_items.items) |*item| if (item.node_index >= node and item.role == .text_field) {
        item.label = title;
    };
    if (result.focused) _ = box.border(r.accent);
}
