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
    /// Path relative to the root the entry was found under. A slice of `path`.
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
    /// Absolute, normalized roots, in the order given. Owned.
    roots: std.ArrayList([]u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    groups: std.ArrayList(Group) = .empty,
    /// Directories and files the scan could not read.
    skipped: usize = 0,

    /// Releases every path and list. `self` is undefined afterwards.
    pub fn deinit(self: *Collection, gpa: Allocator) void {
        for (self.entries.items) |entry| gpa.free(entry.path);
        self.entries.deinit(gpa);
        self.groups.deinit(gpa);
        for (self.roots.items) |root| gpa.free(root);
        self.roots.deinit(gpa);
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

/// Everything that can go wrong while scanning.
pub const ScanError = Allocator.Error || Io.Dir.OpenError || std.process.CurrentPathAllocError;

/// Walks `root` and returns every target file with its digest, sorted by path.
///
/// `root` may be relative to the current directory. Repository metadata
/// directories such as `.git` are pruned, symbolic links are not followed, and
/// unreadable directories are skipped rather than failing the scan. A root
/// that cannot be opened at all is an error: it is the whole request.
/// Caller owns the returned collection; release it with `Collection.deinit`.
pub fn scan(gpa: Allocator, io: Io, root: []const u8) ScanError!Collection {
    const absolute_root = try resolveRoot(gpa, io, root);
    var collection: Collection = .{};
    errdefer collection.deinit(gpa);
    try adoptRoot(gpa, &collection, absolute_root);

    var walker: Walker = .{ .gpa = gpa, .io = io, .root = absolute_root };
    defer walker.deinit();
    try walker.pushRoot();
    try walker.run(&collection);
    collection.skipped = walker.skipped;

    std.mem.sort(Entry, collection.entries.items, {}, entryLessThan);
    try collection.rebuildGroups(gpa);
    return collection;
}

/// Walks every root in `roots` into one collection.
///
/// Entries are sorted by path and duplicates dropped, so overlapping roots
/// such as `~` and `~/workdir` count each file once. Groups span all roots:
/// identical copies under different roots share one group. A root that cannot
/// be opened is counted in `skipped` rather than failing the scan, unlike
/// `scan`, where the one root is the whole request.
/// Caller owns the returned collection; release it with `Collection.deinit`.
pub fn scanAll(gpa: Allocator, io: Io, roots: []const []const u8) ScanError!Collection {
    var collection: Collection = .{};
    errdefer collection.deinit(gpa);
    for (roots) |root| {
        const absolute_root = try resolveRoot(gpa, io, root);
        try adoptRoot(gpa, &collection, absolute_root);

        var walker: Walker = .{ .gpa = gpa, .io = io, .root = absolute_root };
        defer walker.deinit();
        walker.pushRoot() catch |err| switch (err) {
            // Allocation failure must propagate; anything else means the root
            // could not be opened, which is a skip like any unreadable
            // directory.
            error.OutOfMemory => return err,
            else => {
                collection.skipped += 1;
                continue;
            },
        };
        try walker.run(&collection);
        collection.skipped += walker.skipped;
    }

    std.mem.sort(Entry, collection.entries.items, {}, entryLessThan);
    dedupeEntries(gpa, &collection.entries);
    try collection.rebuildGroups(gpa);
    return collection;
}

/// Appends `root` to `collection.roots`. The collection owns `root` once
/// this returns; on failure `root` is freed here.
fn adoptRoot(gpa: Allocator, collection: *Collection, root: []u8) Allocator.Error!void {
    collection.roots.append(gpa, root) catch |err| {
        gpa.free(root);
        return err;
    };
}

/// Drops entries whose absolute path equals the previous kept entry, freeing
/// their paths. `entries` must be sorted by path. Duplicate paths happen when
/// roots overlap, as with `~` and `~/workdir`.
fn dedupeEntries(gpa: Allocator, entries: *std.ArrayList(Entry)) void {
    if (entries.items.len == 0) return;
    var kept: usize = 0;
    for (entries.items[1..]) |entry| {
        if (std.mem.eql(u8, entries.items[kept].path, entry.path)) {
            gpa.free(entry.path);
        } else {
            kept += 1;
            entries.items[kept] = entry;
        }
    }
    entries.shrinkRetainingCapacity(kept + 1);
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

/// Repository metadata plus dependency and build caches: huge, and their
/// contents never hold targets.
fn shouldPrune(name: []const u8) bool {
    const pruned = [_][]const u8{
        ".git",
        ".jj",
        ".hg",
        ".svn",
        ".cache",
        ".zig-cache",
        ".venv",
        ".cargo",
        ".rustup",
        "node_modules",
        "target",
        "__pycache__",
    };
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

const PushRootError = Allocator.Error || Io.Dir.OpenError;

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

    /// Opens the root directory and pushes it onto the stack.
    fn pushRoot(self: *Walker) PushRootError!void {
        const root_dir = try Io.Dir.openDirAbsolute(self.io, self.root, .{ .iterate = true });
        const root_path = self.gpa.dupe(u8, self.root) catch |err| {
            root_dir.close(self.io);
            return err;
        };
        try self.push(root_dir, root_path);
    }

    /// Walks everything below the root pushed by `pushRoot`; a no-op when
    /// the stack is empty.
    fn run(self: *Walker, collection: *Collection) Allocator.Error!void {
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

test "scanAll groups identical files across roots" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "same" });

    const a = try tmp.dir.realPathFileAlloc(io, "a", gpa);
    defer gpa.free(a);
    const b = try tmp.dir.realPathFileAlloc(io, "b", gpa);
    defer gpa.free(b);

    var collection = try scanAll(gpa, io, &.{ a, b });
    defer collection.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), collection.entries.items.len);
    try std.testing.expectEqual(@as(usize, 1), collection.groups.items.len);
    try std.testing.expectEqual(@as(usize, 2), collection.groups.items[0].count);
    try std.testing.expectEqual(@as(usize, 2), collection.roots.items.len);
}

test "scanAll deduplicates files under overlapping roots" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outer/inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/AGENTS.md", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/inner/CLAUDE.md", .data = "two" });

    const outer = try tmp.dir.realPathFileAlloc(io, "outer", gpa);
    defer gpa.free(outer);
    const inner = try tmp.dir.realPathFileAlloc(io, "outer/inner", gpa);
    defer gpa.free(inner);

    var collection = try scanAll(gpa, io, &.{ outer, inner });
    defer collection.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), collection.entries.items.len);
    try std.testing.expect(!std.mem.eql(
        u8,
        collection.entries.items[0].path,
        collection.entries.items[1].path,
    ));
}

test "scanAll counts unopenable roots as skipped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const missing = try std.fs.path.join(gpa, &.{ base, "missing" });
    defer gpa.free(missing);

    var collection = try scanAll(gpa, io, &.{missing});
    defer collection.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), collection.entries.items.len);
    try std.testing.expectEqual(@as(usize, 1), collection.skipped);
    try std.testing.expectEqual(@as(usize, 1), collection.roots.items.len);
}

test "scanAll is failure-atomic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outer/inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/AGENTS.md", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/inner/CLAUDE.md", .data = "two" });

    const outer = try tmp.dir.realPathFileAlloc(io, "outer", gpa);
    defer gpa.free(outer);
    const inner = try tmp.dir.realPathFileAlloc(io, "outer/inner", gpa);
    defer gpa.free(inner);

    try std.testing.checkAllAllocationFailures(gpa, checkScanAll, .{ io, outer, inner });
}

fn checkScanAll(gpa: Allocator, io: Io, outer: []const u8, inner: []const u8) !void {
    var collection = try scanAll(gpa, io, &.{ outer, inner });
    defer collection.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), collection.entries.items.len);
}
