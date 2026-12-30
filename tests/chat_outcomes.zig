//! Loopback replies for rejected or unused image generation.
const std = @import("std");
const testing = std.testing;
const io = testing.io;
const a = testing.allocator;

pub fn expectTools(tools: []const std.json.Value) !void {
    try testing.expectEqual(2, tools.len);
    var search = false;
    var image = false;
    for (tools) |item| {
        const kind = item.object.get("type").?.string;
        if (std.mem.eql(u8, kind, "web_search")) search = true;
        if (std.mem.eql(u8, kind, "function")) {
            try testing.expectEqualStrings("generate_image", item.object.get("name").?.string);
            image = true;
        }
    }
    try testing.expect(search and image);
}

pub fn serveImageOutcomes(listener: *std.Io.net.Server) !void {
    const text_reply = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[" ++
        "{\"type\":\"output_text\",\"text\":\"Text only\"}]}]}";
    const tool_reply = "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\"," ++
        "\"call_id\":\"failed_call\",\"name\":\"generate_image\"," ++
        "\"arguments\":\"{\\\"prompt\\\":\\\"Paint a dot\\\"}\"}]}";
    for (0..4) |step| {
        const conn = try listener.accept(io);
        defer conn.close(io);
        var buffer: [16384]u8 = undefined;
        var reader = conn.reader(io, &buffer);
        const r = &reader.interface;
        const path = if (step == 2) "/v1/images/generations" else "/v1/responses";
        var request_line: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&request_line, "POST {s} HTTP/1.1\r\n", .{path});
        try testing.expectEqualStrings(expected, try r.takeDelimiterInclusive('\n'));
        var n: usize = 0;
        while (true) {
            const header = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "Content-Length: "))
                n = try std.fmt.parseInt(usize, header[16..], 10);
        }
        const request = try r.take(n);
        if (step != 2) {
            const document = try std.json.parseFromSlice(std.json.Value, a, request, .{});
            defer document.deinit();
            try expectTools(document.value.object.get("tools").?.array.items);
            if (step == 3) {
                const input = document.value.object.get("input").?.array.items;
                const output = input[input.len - 1].object;
                try testing.expectEqualStrings("failed_call", output.get("call_id").?.string);
                try testing.expectEqualStrings(
                    "Image generation failed; do not retry this call.",
                    output.get("output").?.string,
                );
            }
        }
        var output: [4096]u8 = undefined;
        var writer = conn.writer(io, &output);
        if (step == 2) {
            try writer.interface.writeAll("HTTP/1.1 401 Unauthorized\r\n" ++
                "Content-Length: 0\r\nConnection: close\r\n\r\n");
        } else {
            const json = if (step == 1) tool_reply else text_reply;
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ json.len, json });
        }
        try writer.interface.flush();
    }
}
