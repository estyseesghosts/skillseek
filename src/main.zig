//! skillseek: finds agent instruction and skill files and edits identical
//! copies together.

const std = @import("std");
const scan = @import("scan.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const root = if (args.len > 1) args[1] else ".";

    var collection = try scan.scan(init.gpa, init.io, root);
    defer collection.deinit(init.gpa);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const writer = &stdout_writer.interface;
    for (collection.entries.items) |entry| {
        try writer.print("{s}\n", .{entry.path});
    }
    try writer.flush();
}
