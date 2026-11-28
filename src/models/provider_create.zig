//! Provider, avatar, and optional first route/key commit as one unit.
const std = @import("std");
const support = @import("zig_kit_support");
const sqlite = support.sqlite;
const catalog = @import("catalog.zig");
const Id = [32]u8;

pub const max_image_bytes = 512 * 1024;
pub const max_image_side = 1024;
pub const schema: [:0]const u8 =
    "CREATE TABLE IF NOT EXISTS provider_avatars (" ++
    "provider_id TEXT NOT NULL PRIMARY KEY REFERENCES providers(id) ON DELETE CASCADE," ++
    "avatar BLOB NOT NULL CHECK(typeof(avatar)='blob' AND length(avatar) > 0))";

// Avatar rows store the numeric value; new entries must be appended.
pub const Builtin = enum(u8) {
    @"302ai" = 1,
    abacus,
    aihubmix,
    anthropic,
    azureai,
    baidu,
    cloudflare,
    cohere,
    deepseek,
    google,
    groq,
    mistral,
    ollama,
    openai,
    openrouter,
    qwen,
    silicon,
    fireworks,
    moonshot,
    jina,
    @"3min-top",
    @"ai-only",
    @"ai-studio",
    ai21,
    aionlabs,
    alayanew,
    allenai,
    @"ant-afu",
    application,
    @"arcee-ai",
    @"aws-bedrock",
    baai,
    baichuan,
    @"baidu-cloud",
    bailian,
    bfl,
    bocha,
    @"bolt-new",
    burncloud,
    bytedance,
    canva,
    cephalon,
    cerebras,
    @"claude-code",
    comfyui,
    composio,
    coze,
    dangbei,
    dashscope,
    databricks,
    deepcogito,
    desearch,
    devv,
    dify,
    dmxapi,
    doc2x,
    dola,
    @"dolphin-ai",
    doubao,
    duck,
    @"essential-ai",
    exa,
    felo,
    firecrawl,
    flowith,
    gamma,
    genspark,
    @"gitee-ai",
    @"github-copilot",
    github,
    glama,
    gpustack,
    grok,
    higress,
    huggingface,
    hyperbolic,
    ideogram,
    ima,
    inceptionlabs,
    infini,
    inflection,
    intel,
    internlm,
    jimeng,
    kling,
    kwaipilot,
    lambda,
    lanyun,
    lepton,
    lingxi,
    liquid,
    litellm,
    lmstudio,
    longcat,
    lovable,
    macos,
    mcp,
    mcpso,
    meta,
    metaso,
    miaoda,
    mineru,
    @"minimax-agent",
    minimax,
    mixedbread,
    modelscope,
    monica,
    n8n,
    @"nami-ai",
    napkin,
    @"netease-youdao",
    newapi,
    nomic,
    notebooklm,
    nousresearch,
    nvidia,
    ocoolai,
    omlx,
    openclaw,
    paddleocr,
    parallel,
    perplexity,
    ph8,
    poe,
    ppio,
    pulse,
    qiniu,
    querit,
    qwencloud,
    @"radeon-cloud",
    @"rapid-mlx",
    recraft,
    relace,
    riverflow,
    runway,
    searxng,
    sensetime,
    serpkite,
    serply,
    skywork,
    smithery,
    sophnet,
    stability,
    step,
    streamlake,
    suno,
    tavily,
    @"tencent-cloud-ti",
    @"tesseract-js",
    @"think-any",
    tingwu,
    tng,
    together,
    tokendance,
    twitter,
    upstage,
    vercel,
    vertexai,
    vidu,
    volcengine,
    voyage,
    wenxin,
    @"workers-ai",
    xiaoyi,
    xinghuo,
    xirang,
    you,
    yuanbao,
    @"z-ai",
    @"zero-one",
    zhida,
    zhipu,
};
pub const Avatar = union(enum) { initial, builtin: Builtin, image: []const u8 };

pub fn decode(bytes: []const u8) Avatar {
    if (bytes.len == 1) {
        const icon = std.enums.fromInt(Builtin, bytes[0]) orelse return .initial;
        return .{ .builtin = icon };
    }
    return if (imageFormat(bytes)) .{ .image = bytes } else .initial;
}

pub fn imageFormat(bytes: []const u8) bool {
    return bytes.len <= max_image_bytes and
        (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") or
            std.mem.startsWith(u8, bytes, "\xff\xd8\xff") or
            std.mem.startsWith(u8, bytes, "GIF87a") or
            std.mem.startsWith(u8, bytes, "GIF89a"));
}

pub const Form = struct {
    name: []const u8,
    avatar: Avatar,
    base_url: []const u8,
    protocol: catalog.Protocol,
    secret: []const u8,
};

const Write = struct {
    form: Form,
    provider: Id,
    route: ?Id = null,
    key: ?Id = null,
    ciphertext: ?[]u8 = null,

    fn insert(w: Write, db: *const sqlite.Database) sqlite.Error!void {
        try catalog.insertOne(db, catalog.insert_provider_sql, &.{
            text(&w.provider), text(w.form.name), .{ .integer = @intFromBool(catalog.new_provider_enabled) },
        });
        const icon_byte = [1]u8{if (w.form.avatar == .builtin) @backingInt(w.form.avatar.builtin) else 0};
        const avatar = switch (w.form.avatar) {
            .initial => null,
            .builtin => &icon_byte,
            .image => |bytes| bytes,
        };
        if (avatar) |bytes| try catalog.insertOne(db, "INSERT INTO provider_avatars(provider_id,avatar) VALUES(?1,?2)", &.{ text(&w.provider), .{ .blob = bytes } });
        if (w.route) |route| {
            try catalog.insertOne(db, catalog.insert_endpoint_sql, &.{
                text(&route),          text(&w.provider),
                text("默认线路"),
                text(w.form.base_url), text(@tagName(w.form.protocol)),
            });
            if (w.key) |key| try catalog.insertOne(db, catalog.insert_key_sql, &.{
                text(&key),                  text(&route),                                          .null_value, text(catalog.key_mask),
                .{ .blob = w.ciphertext.? }, .{ .integer = @intFromBool(catalog.new_key_enabled) },
            });
        }
    }
};

pub fn create(db: catalog.Catalog, a: std.mem.Allocator, form: Form) catalog.ApplyError!Id {
    if (!catalog.validRequired(form.name, catalog.max_name_bytes) or
        (form.avatar == .image and !imageFormat(form.avatar.image)) or
        (form.base_url.len != 0 and !catalog.route_url.valid(form.base_url)) or
        (form.secret.len != 0 and (form.base_url.len == 0 or
            !catalog.validRequired(form.secret, catalog.max_secret_bytes)))) return error.InvalidInput;
    var write: Write = .{ .form = form, .provider = try db.newId() };
    if (form.base_url.len != 0) write.route = try db.newId();
    if (form.secret.len != 0) {
        write.key = try db.newId();
        write.ciphertext = try support.secrets.seal(a, form.secret);
    }
    defer if (write.ciphertext) |ciphertext| a.free(ciphertext);
    try db.db.transaction(write, struct {
        fn run(target: *const sqlite.Database, w: Write) sqlite.Error!void {
            try w.insert(target);
        }
    }.run);
    return write.provider;
}

const text = catalog.text;
