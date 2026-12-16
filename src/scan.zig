//! Finds AGENTS.md, CLAUDE.md and skill files under a root directory.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const files = @import("files.zig");

pub const Digest = files.Digest;

/// One matching file on disk.
pub const Entry = struct {
    /// Absolute path. Owned by the collection.
    path: []u8,
    /// Path relative to the collection root. A slice of `path`.
    rel_path: []const u8,
    /// Final path component. A slice of `path`.
    name: []const u8,
    digest: Digest,
    /// Index into `Collection.groups`.
    group: usize = 0,
};

/// Files sharing a name and a content digest.
pub const Group = struct {
    name: []const u8,
    digest: Digest,
    count: usize,
};

/// The result of one scan.
pub const Collection = struct {
    /// Absolute, normalized root. Owned.
    root: []u8,
    entries: std.ArrayList(Entry) = .empty,
    groups: std.ArrayList(Group) = .empty,
    /// Directories and files the scan could not read.
    skipped: usize = 0,

    /// Releases every path and list. `self` is undefined afterwards.
    pub fn deinit(self: *Collection, gpa: Allocator) void {
        for (self.entries.items) |entry| gpa.free(entry.path);
        self.entries.deinit(gpa);
        self.groups.deinit(gpa);
        gpa.free(self.root);
        self.* = undefined;
    }

    /// Recomputes `groups` and every entry's `group` index from the current
    /// digests. Group names and digests borrow from `entries`.
    pub fn rebuildGroups(self: *Collection, gpa: Allocator) Allocator.Error!void {
        // Build into temporaries and publish only on success, so an allocation
        // failure cannot leave entries pointing at a half-built group list.
        var fresh: std.ArrayList(Group) = .empty;
        errdefer fresh.deinit(gpa);
        const assignment = try gpa.alloc(usize, self.entries.items.len);
        errdefer gpa.free(assignment);
        var map: std.HashMapUnmanaged(GroupKey, usize, GroupContext, std.hash_map.default_max_load_percentage) =
            .empty;
        defer map.deinit(gpa);

        for (self.entries.items, 0..) |entry, index| {
            const key: GroupKey = .{ .name = entry.name, .digest = entry.digest };
            const result = try map.getOrPut(gpa, key);
            if (!result.found_existing) {
                result.value_ptr.* = fresh.items.len;
                try fresh.append(gpa, .{
                    .name = entry.name,
                    .digest = entry.digest,
                    .count = 0,
                });
            }
            const group_index = result.value_ptr.*;
            fresh.items[group_index].count += 1;
            assignment[index] = group_index;
        }

        // Nothing below can fail.
        var old = self.groups;
        self.groups = fresh;
        fresh = .empty;
        old.deinit(gpa);
        for (self.entries.items, assignment) |*entry, group_index| entry.group = group_index;
        gpa.free(assignment);
    }
};

const GroupKey = struct {
    name: []const u8,
    digest: Digest,
};

const GroupContext = struct {
    pub fn hash(_: GroupContext, key: GroupKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.name);
        hasher.update(&key.digest);
        return hasher.final();
    }

    pub fn eql(_: GroupContext, a: GroupKey, b: GroupKey) bool {
        return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, &a.digest, &b.digest);
    }
};

/// Walks `root` and returns every target file with its digest, sorted by path.
///
/// `root` may be relative to the current directory. Repository metadata
/// directories such as `.git` are pruned, symbolic links are not followed, and
/// unreadable directories are skipped rather than failing the scan.
/// Caller owns the returned collection; release it with `Collection.deinit`.
pub fn scan(gpa: Allocator, io: Io, root: []const u8) !Collection {
    const absolute_root = try resolveRoot(gpa, io, root);
    var collection: Collection = .{ .root = absolute_root };
    errdefer collection.deinit(gpa);

    var walker: Walker = .{ .gpa = gpa, .io = io, .root = absolute_root };
    defer walker.deinit();
    try walker.run(&collection);
    collection.skipped = walker.skipped;

    std.mem.sort(Entry, collection.entries.items, {}, entryLessThan);
    try collection.rebuildGroups(gpa);
    return collection;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

fn resolveRoot(gpa: Allocator, io: Io, root: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(root)) return std.fs.path.resolve(gpa, &.{root});
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    return std.fs.path.resolve(gpa, &.{ cwd, root });
}

/// Returns whether `path` names a file the tool cares about.
///
/// A `SKILL.md` counts only when it sits exactly two levels below a directory
/// named `skills`, as in `skills/<name>/SKILL.md`.
fn isTarget(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    if (std.mem.eql(u8, name, "AGENTS.md")) return true;
    if (std.mem.eql(u8, name, "CLAUDE.md")) return true;
    if (std.mem.eql(u8, name, "SKILL.md")) {
        const parent = std.fs.path.dirname(path) orelse return false;
        const grandparent = std.fs.path.dirname(parent) orelse return false;
        return std.mem.eql(u8, std.fs.path.basename(grandparent), "skills");
    }
    return false;
}

/// Directories whose contents never hold targets and can be huge.
fn shouldPrune(name: []const u8) bool {
    const pruned = [_][]const u8{ ".git", ".jj", ".hg", ".svn" };
    for (pruned) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

const StackItem = struct {
    dir: Io.Dir,
    path: []u8,
    iter: Io.Dir.Iterator,
};

/// An iterative depth-first walk with an explicit stack, so depth is bounded
/// only by memory and the file descriptor limit.
const Walker = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    stack: std.ArrayList(StackItem) = .empty,
    skipped: usize = 0,

    fn deinit(self: *Walker) void {
        for (self.stack.items) |item| {
            item.dir.close(self.io);
            self.gpa.free(item.path);
        }
        self.stack.deinit(self.gpa);
    }

    fn run(self: *Walker, collection: *Collection) !void {
        const root_dir = try Io.Dir.openDirAbsolute(self.io, self.root, .{ .iterate = true });
        const root_path = self.gpa.dupe(u8, self.root) catch |err| {
            root_dir.close(self.io);
            return err;
        };
        try self.push(root_dir, root_path);

        while (self.stack.items.len > 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            const dir = top.dir;
            const dir_path = top.path;
            const maybe_entry = top.iter.next(self.io) catch {
                self.pop();
                self.skipped += 1;
                continue;
            };
            const entry = maybe_entry orelse {
                self.pop();
                continue;
            };
            var kind = entry.kind;
            if (kind == .unknown) {
                // Some filesystems leave the type out of the directory entry.
                const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch {
                    self.skipped += 1;
                    continue;
                };
                kind = stat.kind;
            }
            switch (kind) {
                .directory => {
                    if (shouldPrune(entry.name)) continue;
                    // `push` releases both on failure, so the caller must not
                    // also free the path on an error return.
                    const child_path = try std.fs.path.join(self.gpa, &.{ dir_path, entry.name });
                    // One unreadable or vanished directory must not abort a
                    // scan of the whole tree; count it and keep going.
                    const child_dir = dir.openDir(self.io, entry.name, .{ .iterate = true }) catch {
                        self.gpa.free(child_path);
                        self.skipped += 1;
                        continue;
                    };
                    try self.push(child_dir, child_path);
                },
                .file => {
                    const path = try std.fs.path.join(self.gpa, &.{ dir_path, entry.name });
                    errdefer self.gpa.free(path);
                    if (!isTarget(path)) {
                        self.gpa.free(path);
                        continue;
                    }
                    const content = dir.readFileAlloc(
                        self.io,
                        entry.name,
                        self.gpa,
                        .limited(files.max_file_bytes),
                    ) catch {
                        self.gpa.free(path);
                        self.skipped += 1;
                        continue;
                    };
                    defer self.gpa.free(content);
                    const rel = path[self.root.len..];
                    try collection.entries.append(self.gpa, .{
                        .path = path,
                        .rel_path = if (rel.len > 0 and rel[0] == std.fs.path.sep) rel[1..] else rel,
                        .name = std.fs.path.basename(path),
                        .digest = files.digest(content),
                    });
                },
                else => {},
            }
        }
    }

    /// Takes ownership of `dir` and `path` on success.
    fn push(self: *Walker, dir: Io.Dir, path: []u8) !void {
        errdefer self.gpa.free(path);
        errdefer dir.close(self.io);
        try self.stack.append(self.gpa, .{ .dir = dir, .path = path, .iter = dir.iterate() });
    }

    fn pop(self: *Walker) void {
        // Every caller checks the stack is non-empty.
        const item = self.stack.pop().?;
        item.dir.close(self.io);
        self.gpa.free(item.path);
    }
};

test isTarget {
    try std.testing.expect(isTarget("/home/me/AGENTS.md"));
    try std.testing.expect(isTarget("/home/me/CLAUDE.md"));
    try std.testing.expect(isTarget("/home/me/skills/writing/SKILL.md"));
    try std.testing.expect(isTarget("/home/me/skills/writing/nested/SKILL.md") == false);
    try std.testing.expect(isTarget("/home/me/SKILL.md") == false);
    try std.testing.expect(isTarget("/home/me/notes/AGENTS.txt") == false);
}

test "scan finds targets and skips repository metadata" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for ([_][]const u8{ "project", "other", "skills/writing", "skills/empty", "stray", ".git" }) |sub_path| {
        try tmp.dir.createDirPath(io, sub_path);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "root agents" });
    try tmp.dir.writeFile(io, .{ .sub_path = "CLAUDE.md", .data = "root agents" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skills/writing/SKILL.md", .data = "skill" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skills/empty/README.md", .data = "not a skill" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stray/SKILL.md", .data = "not under skills" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/AGENTS.md", .data = "ignored" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var collection = try scan(gpa, io, root);
    defer collection.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 5), collection.entries.items.len);
    for (collection.entries.items) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.path, ".git") == null);
    }
}

test "rebuildGroups is failure-atomic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |sub_path| try tmp.dir.createDirPath(io, sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/AGENTS.md", .data = "other" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var collection = try scan(gpa, io, root);
    defer collection.deinit(gpa);

    const expected_groups = try gpa.dupe(Group, collection.groups.items);
    defer gpa.free(expected_groups);
    const expected_assignment = try gpa.alloc(usize, collection.entries.items.len);
    defer gpa.free(expected_assignment);
    for (collection.entries.items, 0..) |entry, i| expected_assignment[i] = entry.group;

    try std.testing.checkAllAllocationFailures(gpa, checkRebuild, .{
        &collection,
        expected_groups,
        expected_assignment,
    });
}

fn checkRebuild(
    gpa: Allocator,
    collection: *Collection,
    expected_groups: []const Group,
    expected_assignment: []const usize,
) !void {
    const result = collection.rebuildGroups(gpa);
    // The published state must be complete whether the rebuild succeeded or
    // ran out of memory.
    try std.testing.expectEqual(expected_groups.len, collection.groups.items.len);
    for (collection.groups.items, expected_groups) |got, want| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqual(want.count, got.count);
    }
    for (collection.entries.items, 0..) |entry, i| {
        try std.testing.expectEqual(expected_assignment[i], entry.group);
    }
    // Let the allocation-failure harness see that the injected OOM is handled.
    try result;
}

test "scan groups identical files by name and digest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for ([_][]const u8{ "a", "b", "c", "d" }) |sub_path| try tmp.dir.createDirPath(io, sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/CLAUDE.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "d/AGENTS.md", .data = "different" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var collection = try scan(gpa, io, root);
    defer collection.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), collection.groups.items.len);
    var agents_copies: usize = 0;
    for (collection.entries.items) |entry| {
        const group = collection.groups.items[entry.group];
        if (std.mem.eql(u8, entry.name, "AGENTS.md") and group.count == 2) agents_copies += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), agents_copies);
}
