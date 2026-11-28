//! Worker-owned activity; call text is immutable once its image round is published.
const wire = @import("zig_kit_ai");
const activity = wire.Activity;

pub const Item = struct {
    usage: wire.Usage = .{},
    call: ?usize = null,
    outcome: ?activity.ImageOutcome = null,
};

pub const Journal = struct {
    len: usize = 0,
    calls: [activity.image_limit]wire.ImageCall = undefined,
    rounds: [activity.round_limit]Item = undefined,

    pub fn project(j: *const Journal, out: *[activity.round_limit]activity.Round) []const activity.Round {
        for (j.rounds[0..j.len], out[0..j.len]) |item, *round| round.* = .{
            .usage = item.usage,
            .image = if (item.call) |index| .{
                .id = j.calls[index].id(),
                .prompt = j.calls[index].prompt(),
                .size = j.calls[index].size(),
                .outcome = item.outcome,
            } else null,
        };
        return out[0..j.len];
    }

    /// Preserve the existing conversation total: only chat rounds, not image requests.
    pub fn chatUsage(j: *const Journal) wire.Usage {
        if (j.len == 0) return .{};
        var usage: wire.Usage = .{ .input = 0, .output = 0 };
        for (j.rounds[0..j.len]) |item| {
            if (item.call != null) continue;
            usage.input = sum(usage.input, item.usage.input);
            usage.output = sum(usage.output, item.usage.output);
        }
        return usage;
    }
};

fn sum(a: ?u64, b: ?u64) ?u64 {
    return (a orelse return null) +| (b orelse return null);
}
