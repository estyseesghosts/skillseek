//! Turns a path-sorted file list into a collapsible directory tree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const scan = @import("scan.zig");

/// One node of the directory tree. Node 0 is the root and is never displayed.
pub const Node = struct {
    /// Path component. Borrowed from an entry path; empty for the root.
    name: []const u8,
    parent: ?usize,
    /// Children in path order, directories and files interleaved.
    children: std.ArrayList(Child) = .empty,
};

pub const Child = union(enum) {
    dir: usize,
    file: usize,
};

pub const Tree = struct {
    nodes: std.ArrayList(Node) = .empty,

    pub fn deinit(self: *Tree, gpa: Allocator) void {
        for (self.nodes.items) |*node| node.children.deinit(gpa);
        self.nodes.deinit(gpa);
        self.* = undefined;
    }

    /// Builds a tree from `entries`, which must be sorted by path.
    pub fn build(gpa: Allocator, entries: []const scan.Entry) Allocator.Error!Tree {
        var tree: Tree = .{};
        errdefer tree.deinit(gpa);
        try tree.nodes.append(gpa, .{ .name = "", .parent = null });

        var chain: std.ArrayList(usize) = .empty;
        defer chain.deinit(gpa);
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
            chain.shrinkRetainingCapacity(common);

            for (current.items[common..]) |component| {
                const parent = if (chain.items.len == 0) 0 else chain.items[chain.items.len - 1];
                const node_index = tree.nodes.items.len;
                try tree.nodes.append(gpa, .{ .name = component, .parent = parent });
                try tree.nodes.items[parent].children.append(gpa, .{ .dir = node_index });
                try chain.append(gpa, node_index);
            }

            const parent = if (chain.items.len == 0) 0 else chain.items[chain.items.len - 1];
            try tree.nodes.items[parent].children.append(gpa, .{ .file = entry_index });

            previous.clearRetainingCapacity();
            try previous.appendSlice(gpa, current.items);
        }
        return tree;
    }

    /// Returns the visible rows in display order.
    ///
    /// `expanded` has one flag per node and must be `nodes.items.len` long.
    /// The root is always expanded; every other directory is expanded only
    /// when its flag is set.
    pub fn flatten(
        self: *const Tree,
        gpa: Allocator,
        expanded: []const bool,
    ) Allocator.Error!std.ArrayList(Row) {
        assert(expanded.len == self.nodes.items.len);
        var rows: std.ArrayList(Row) = .empty;
        errdefer rows.deinit(gpa);

        const Frame = struct { node: usize, depth: usize, next_child: usize };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(gpa);
        try stack.append(gpa, .{ .node = 0, .depth = 0, .next_child = 0 });

        while (stack.items.len > 0) {
            const frame = &stack.items[stack.items.len - 1];
            const node = &self.nodes.items[frame.node];
            if (frame.next_child >= node.children.items.len) {
                _ = stack.pop();
                continue;
            }
            const child = node.children.items[frame.next_child];
            frame.next_child += 1;
            switch (child) {
                .dir => |dir_index| {
                    const is_expanded = expanded[dir_index];
                    try rows.append(gpa, .{ .dir = .{
                        .node = dir_index,
                        .depth = frame.depth,
                        .name = self.nodes.items[dir_index].name,
                        .expanded = is_expanded,
                    } });
                    if (is_expanded) {
                        try stack.append(gpa, .{
                            .node = dir_index,
                            .depth = frame.depth + 1,
                            .next_child = 0,
                        });
                    }
                },
                .file => |entry_index| {
                    try rows.append(gpa, .{ .file = .{
                        .entry = entry_index,
                        .depth = frame.depth,
                    } });
                },
            }
        }
        return rows;
    }
};

/// One display line.
pub const Row = union(enum) {
    dir: DirRow,
    file: FileRow,
};

pub const DirRow = struct {
    /// Index into `Tree.nodes`.
    node: usize,
    depth: usize,
    name: []const u8,
    expanded: bool,
};

pub const FileRow = struct {
    /// Index into `scan.Collection.entries`.
    entry: usize,
    depth: usize,
};

test "flatten shows only the top level when collapsed" {
    const gpa = std.testing.allocator;
    const entries = [_]scan.Entry{
        fakeEntry("AGENTS.md"),
        fakeEntry("a/AGENTS.md"),
        fakeEntry("a/b/CLAUDE.md"),
    };
    var tree_model = try Tree.build(gpa, &entries);
    defer tree_model.deinit(gpa);
    const expanded = try gpa.alloc(bool, tree_model.nodes.items.len);
    defer gpa.free(expanded);
    @memset(expanded, false);

    var rows = try tree_model.flatten(gpa, expanded);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    try expectFile(rows.items[0], 0, "AGENTS.md", &entries);
    try expectDir(rows.items[1], 0, "a", false);
}

test "flatten walks expanded directories in path order" {
    const gpa = std.testing.allocator;
    const entries = [_]scan.Entry{
        fakeEntry("AGENTS.md"),
        fakeEntry("a/AGENTS.md"),
        fakeEntry("a/b/CLAUDE.md"),
        fakeEntry("a/skills/x/SKILL.md"),
        fakeEntry("c/SKILL.md"),
    };
    var tree_model = try Tree.build(gpa, &entries);
    defer tree_model.deinit(gpa);
    const expanded = try gpa.alloc(bool, tree_model.nodes.items.len);
    defer gpa.free(expanded);
    @memset(expanded, true);

    var rows = try tree_model.flatten(gpa, expanded);
    defer rows.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 10), rows.items.len);
    try expectFile(rows.items[0], 0, "AGENTS.md", &entries);
    try expectDir(rows.items[1], 0, "a", true);
    try expectFile(rows.items[2], 1, "AGENTS.md", &entries);
    try expectDir(rows.items[3], 1, "b", true);
    try expectFile(rows.items[4], 2, "CLAUDE.md", &entries);
    try expectDir(rows.items[5], 1, "skills", true);
    try expectDir(rows.items[6], 2, "x", true);
    try expectFile(rows.items[7], 3, "SKILL.md", &entries);
    try expectDir(rows.items[8], 0, "c", true);
    try expectFile(rows.items[9], 1, "SKILL.md", &entries);
}

fn expectDir(row: Row, depth: usize, name: []const u8, expanded: bool) !void {
    switch (row) {
        .dir => |dir| {
            try std.testing.expectEqual(depth, dir.depth);
            try std.testing.expectEqualStrings(name, dir.name);
            try std.testing.expectEqual(expanded, dir.expanded);
        },
        .file => return error.ExpectedDirectory,
    }
}

fn expectFile(row: Row, depth: usize, name: []const u8, entries: []const scan.Entry) !void {
    switch (row) {
        .file => |file| {
            try std.testing.expectEqual(depth, file.depth);
            try std.testing.expectEqualStrings(name, entries[file.entry].name);
        },
        .dir => return error.ExpectedFile,
    }
}

fn fakeEntry(rel_path: []const u8) scan.Entry {
    return .{
        // The tests never write through `path`; it only satisfies the owned-slice field.
        .path = @constCast(rel_path),
        .rel_path = rel_path,
        .name = std.fs.path.basename(rel_path),
        .digest = std.mem.zeroes(scan.Digest),
    };
}
