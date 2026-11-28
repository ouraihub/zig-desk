//! Copy durable history without replaying requests or duplicating accounting.
const sqlite = @import("zig_kit_support").sqlite;
const extras = @import("chat_extras.zig");
const int = extras.int;
const Value = sqlite.Value;

pub fn run(db: *const sqlite.Database, conversation: i64, turn: ?i64, attempt: ?i64) extras.Error!i64 {
    const suffix: []const u8 = if (turn == null) "（副本）" else "（分支）";
    const id = try extras.insert(db, "INSERT INTO conversations(title,model,effort) " ++
        "SELECT substr(title,1,76)||?2,model,effort FROM conversations WHERE id=?1", &.{ int(conversation), .{ .text = suffix } });
    const params = [4]Value{ int(id), int(conversation), if (turn) |v| int(v) else .null_value, if (attempt) |v| int(v) else .null_value };
    _ = try db.execute("INSERT INTO turns(conversation_id,position,input) " ++
        "SELECT ?1,t.position,t.input FROM turns t WHERE t.conversation_id=?2 AND " ++
        "(?3 IS NULL OR t.position<=(SELECT position FROM turns WHERE id=?3)) " ++
        "ORDER BY t.position", params[0..3]);
    _ = try db.execute("INSERT INTO attempts(turn_id,position,parent_position,model,effort," ++
        "status,output,chosen,finished_ms) SELECT dest.id,a.position," ++
        "CASE WHEN src.id IS NOT ?3 THEN a.parent_position END,a.model,a.effort,a.status," ++
        "a.output,CASE WHEN src.id=?3 THEN a.status='completed' ELSE a.chosen END,a.finished_ms " ++
        "FROM turns src JOIN turns dest ON dest.position=src.position " ++
        "JOIN attempts a ON a.turn_id=src.id WHERE src.conversation_id=?2 " ++
        "AND dest.conversation_id=?1 AND (src.id IS NOT ?3 OR a.id=?4) ORDER BY src.position,a.position", &params);
    try (extras.Store{ .db = db }).copyBranch(conversation, id);
    return id;
}
