//! Product-owned UI strings. Dynamic identities and user text never enter this table.
const kit = @import("zig_kit_design");
pub const Locale = kit.locale.Locale;

pub const Key = enum {
    settings_models,
    settings_search,
    settings_mcp,
    settings_usage,
    settings_appearance,
    settings_logs,
    settings_no_match,
    settings_search_placeholder,
    action_back,
    action_save,
    action_cancel,
    action_test,
    action_retry,
    action_discard,
    status_testing,
    status_saved,
    status_unavailable,
    error_storage_read,
    error_storage_write,
    error_transport_unavailable,
};

pub fn text(locale: Locale, key: Key) []const u8 {
    return switch (locale) {
        .zh_cn => chinese(key),
        .en_us => english(key),
    };
}

fn chinese(key: Key) []const u8 {
    return switch (key) {
        .settings_models => "模型服务",
        .settings_search => "网络搜索",
        .settings_mcp => "MCP 工具",
        .settings_usage => "用量统计",
        .settings_appearance => "外观",
        .settings_logs => "后台日志",
        .settings_no_match => "没有匹配的设置项",
        .settings_search_placeholder => "搜索设置",
        .action_back => "返回",
        .action_save => "保存",
        .action_cancel => "取消",
        .action_test => "检测",
        .action_retry => "重试",
        .action_discard => "放弃修改",
        .status_testing => "正在检测…",
        .status_saved => "已保存。",
        .status_unavailable => "不可用。",
        .error_storage_read => "无法读取设置。",
        .error_storage_write => "无法保存设置。",
        .error_transport_unavailable => "网络传输不可用。",
    };
}

fn english(key: Key) []const u8 {
    return switch (key) {
        .settings_models => "Model Providers",
        .settings_search => "Web Search",
        .settings_mcp => "MCP Tools",
        .settings_usage => "Usage",
        .settings_appearance => "Appearance",
        .settings_logs => "Background Logs",
        .settings_no_match => "No matching settings",
        .settings_search_placeholder => "Search settings",
        .action_back => "Back",
        .action_save => "Save",
        .action_cancel => "Cancel",
        .action_test => "Test",
        .action_retry => "Retry",
        .action_discard => "Discard changes",
        .status_testing => "Testing…",
        .status_saved => "Saved.",
        .status_unavailable => "Unavailable.",
        .error_storage_read => "Unable to read settings.",
        .error_storage_write => "Unable to save settings.",
        .error_transport_unavailable => "Network transport unavailable.",
    };
}

test "every product key has nonempty Chinese and English text" {
    const std = @import("std");
    inline for (std.enums.values(Key)) |key| {
        try std.testing.expect(text(.zh_cn, key).len != 0);
        try std.testing.expect(text(.en_us, key).len != 0);
    }
}
