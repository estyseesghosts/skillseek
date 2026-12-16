//! Turns a path-sorted file list into indented tree rows.

const std = @import("std");
const Allocator = std.mem.Allocator;

const scan = @import("scan.zig");

/// One display line: a directory header or a target file.
pub const Row = union(enum) {
    dir: struct { depth: usize, name: []const u8 },
    file: struct { depth: usize, entry: usize },
};

pub const Rows = struct {
    items: []Row,

    pub fn deinit(self: *Rows, gpa: Allocator) void {
        gpa.free(self.items);
        self.* = undefined;
    }
};

/// Builds one row per directory that leads to a target and one row per target.
///
/// `entries` must be sorted by path, as `scan.scan` returns them. Directory
/// rows appear once, in path order, before their contents.
pub fn build(gpa: Allocator, entries: []const scan.Entry) Allocator.Error!Rows {
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(gpa);
    var previous: std.ArrayList([]const u8) = .empty;
    defer previous.deinit(gpa);
    var current: std.ArrayList([]const u8) = .empty;
    defer current.deinit(gpa);

    for (entries, 0..) |entry, entry_index| {
        current.clearRetainingCapacity();
        if (std.fs.path.dirname(entry.rel_path)) |dir_part| {
            var components = std.mem.splitScalar(u8, dir_part, std.fs.path.sep);
            while (components.next()) |component| try current.append(gpa, component);
        }

        var common: usize = 0;
        while (common < previous.items.len and
            common < current.items.len and
            std.mem.eql(u8, previous.items[common], current.items[common]))
        {
            common += 1;
        }
        for (current.items[common..], common..) |name, depth| {
            try rows.append(gpa, .{ .dir = .{ .depth = depth, .name = name } });
        }
        try rows.append(gpa, .{ .file = .{ .depth = current.items.len, .entry = entry_index } });

        previous.clearRetainingCapacity();
        try previous.appendSlice(gpa, current.items);
    }
    return .{ .items = try rows.toOwnedSlice(gpa) };
}

/// Returns the entry index of a file row, or null for a directory row.
pub fn entryIndex(row: Row) ?usize {
    return switch (row) {
        .file => |file| file.entry,
        .dir => null,
    };
}

test "build nests directories once" {
    const gpa = std.testing.allocator;
    const entries = [_]scan.Entry{
        fakeEntry("AGENTS.md"),
        fakeEntry("a/AGENTS.md"),
        fakeEntry("a/b/CLAUDE.md"),
        fakeEntry("a/skills/x/SKILL.md"),
        fakeEntry("c/SKILL.md"),
    };
    var rows = try build(gpa, &entries);
    defer rows.deinit(gpa);

    const expected = [_]struct { dir: bool, depth: usize, name: []const u8 }{
        .{ .dir = false, .depth = 0, .name = "AGENTS.md" },
        .{ .dir = true, .depth = 0, .name = "a" },
        .{ .dir = false, .depth = 1, .name = "AGENTS.md" },
        .{ .dir = true, .depth = 1, .name = "b" },
        .{ .dir = false, .depth = 2, .name = "CLAUDE.md" },
        .{ .dir = true, .depth = 1, .name = "skills" },
        .{ .dir = true, .depth = 2, .name = "x" },
        .{ .dir = false, .depth = 3, .name = "SKILL.md" },
        .{ .dir = true, .depth = 0, .name = "c" },
        .{ .dir = false, .depth = 1, .name = "SKILL.md" },
    };
    try std.testing.expectEqual(expected.len, rows.items.len);
    for (expected, rows.items) |want, row| {
        switch (row) {
            .dir => |dir| {
                try std.testing.expect(want.dir);
                try std.testing.expectEqual(want.depth, dir.depth);
                try std.testing.expectEqualStrings(want.name, dir.name);
            },
            .file => |file| {
                try std.testing.expect(!want.dir);
                try std.testing.expectEqual(want.depth, file.depth);
                try std.testing.expectEqualStrings(want.name, std.fs.path.basename(entries[file.entry].rel_path));
            },
        }
    }
}

fn fakeEntry(rel_path: []const u8) scan.Entry {
    return .{
        // The test never writes through `path`; it only satisfies the owned-slice field.
        .path = @constCast(rel_path),
        .rel_path = rel_path,
        .name = std.fs.path.basename(rel_path),
        .digest = std.mem.zeroes(scan.Digest),
    };
}
