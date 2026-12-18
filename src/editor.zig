//! Resolves the user's editor and applies one edit to identical copies.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const files = @import("files.zig");
const scan = @import("scan.zig");

pub const ResolveError = error{ EditorNotSet, EmptyCommand, InvalidQuoting } || Allocator.Error;

pub const Command = struct {
    argv: [][]u8,

    /// Takes the editor command from $VISUAL, then $EDITOR.
    pub fn resolve(gpa: Allocator, environ_map: *const std.process.Environ.Map) ResolveError!Command {
        const text = environ_map.get("VISUAL") orelse
            environ_map.get("EDITOR") orelse
            return error.EditorNotSet;
        return parse(gpa, text);
    }

    pub fn deinit(self: *Command, gpa: Allocator) void {
        for (self.argv) |arg| gpa.free(arg);
        gpa.free(self.argv);
        self.* = undefined;
    }
};

/// Splits a command line into words, honoring single quotes, double quotes and
/// backslash escapes outside quotes.
pub fn parse(gpa: Allocator, text: []const u8) ResolveError!Command {
    var argv: std.ArrayList([]u8) = .empty;
    errdefer {
        for (argv.items) |arg| gpa.free(arg);
        argv.deinit(gpa);
    }
    var word: std.ArrayList(u8) = .empty;
    defer word.deinit(gpa);
    var in_word = false;
    var quote: ?u8 = null;

    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote) |active| {
            if (c == active) {
                quote = null;
            } else {
                try word.append(gpa, c);
            }
            continue;
        }
        switch (c) {
            ' ', '\t' => {
                if (in_word) {
                    const owned = try word.toOwnedSlice(gpa);
                    errdefer gpa.free(owned);
                    try argv.append(gpa, owned);
                    in_word = false;
                }
            },
            '\'', '"' => {
                quote = c;
                in_word = true;
            },
            '\\' => {
                i += 1;
                if (i >= text.len) break;
                try word.append(gpa, text[i]);
                in_word = true;
            },
            else => {
                try word.append(gpa, c);
                in_word = true;
            },
        }
    }
    if (quote != null) return error.InvalidQuoting;
    if (in_word) {
        const owned = try word.toOwnedSlice(gpa);
        errdefer gpa.free(owned);
        try argv.append(gpa, owned);
    }
    if (argv.items.len == 0) return error.EmptyCommand;
    return .{ .argv = try argv.toOwnedSlice(gpa) };
}

pub const Outcome = struct {
    editor_ok: bool,
    changed: bool = false,
    /// Copies written, not counting the edited file.
    synced: usize = 0,
    /// Copies skipped because they no longer matched the pre-edit hash.
    diverged: usize = 0,
    /// Copies that could not be read or written.
    failed: usize = 0,
};

/// Runs the editor on one entry, then writes the result to every other entry
/// with the same name and the same original digest.
///
/// Updates digests and groups in `collection` to match the disk. A failed
/// editor run only refreshes the edited entry's digest; nothing is propagated.
pub fn editEntry(
    gpa: Allocator,
    io: Io,
    collection: *scan.Collection,
    entry_index: usize,
    argv_prefix: []const []const u8,
) !Outcome {
    const entry = &collection.entries.items[entry_index];
    const path = entry.path;
    // Hash the file now instead of trusting the last scan: it may have changed
    // on disk since, and the pre-edit hash decides which copies are synced.
    const old_digest = files.digestAbsolute(gpa, io, path, .limited(files.max_file_bytes)) catch
        entry.digest;

    const argv = try gpa.alloc([]const u8, argv_prefix.len + 1);
    defer gpa.free(argv);
    for (argv_prefix, 0..) |arg, i| argv[i] = arg;
    argv[argv_prefix.len] = path;

    var child = try std.process.spawn(io, .{ .argv = argv });
    const term = try child.wait(io);

    if (!term.success()) {
        entry.digest = hashOrKeep(gpa, io, path, entry.digest);
        try collection.rebuildGroups(gpa);
        return .{ .editor_ok = false };
    }

    const content = try files.readAllAbsolute(gpa, io, path, .limited(files.max_file_bytes));
    defer gpa.free(content);
    const new_digest = files.digest(content);
    if (std.mem.eql(u8, &new_digest, &old_digest)) {
        entry.digest = new_digest;
        try collection.rebuildGroups(gpa);
        return .{ .editor_ok = true };
    }

    return applyEdit(gpa, io, collection, entry_index, old_digest, content, new_digest);
}

/// Writes `content` to every entry other than `entry_index` that shares its
/// name and still holds `old_digest` on disk, then republishes the edited
/// entry as `new_digest` and rebuilds the groups.
///
/// This is the propagation half of an edit, shared by the editor flow and the
/// CLI's `sync`. A copy that changed on disk since the last scan is counted
/// in `diverged` and never clobbered; a copy that cannot be read or written
/// is counted in `failed`. Every digest written to `collection` matches the
/// disk, even when a copy fails.
pub fn applyEdit(
    gpa: Allocator,
    io: Io,
    collection: *scan.Collection,
    entry_index: usize,
    old_digest: files.Digest,
    content: []const u8,
    new_digest: files.Digest,
) Allocator.Error!Outcome {
    return propagate(gpa, io, collection, entry_index, old_digest, content, new_digest, .apply);
}

/// Reports what `applyEdit` would do without writing any file or changing
/// `collection`. Counts copies that would be synced, copies that diverged on
/// disk, and copies that cannot be hashed; write failures only appear when
/// applying.
pub fn previewEdit(
    gpa: Allocator,
    io: Io,
    collection: *scan.Collection,
    entry_index: usize,
    old_digest: files.Digest,
    content: []const u8,
    new_digest: files.Digest,
) Allocator.Error!Outcome {
    return propagate(gpa, io, collection, entry_index, old_digest, content, new_digest, .dry_run);
}

const ApplyMode = enum { apply, dry_run };

fn propagate(
    gpa: Allocator,
    io: Io,
    collection: *scan.Collection,
    entry_index: usize,
    old_digest: files.Digest,
    content: []const u8,
    new_digest: files.Digest,
    mode: ApplyMode,
) Allocator.Error!Outcome {
    var outcome: Outcome = .{ .editor_ok = true, .changed = true };
    const entry = &collection.entries.items[entry_index];
    const name = entry.name;
    for (collection.entries.items) |*other| {
        if (other == entry) continue;
        if (!std.mem.eql(u8, other.name, name)) continue;
        if (!std.mem.eql(u8, &other.digest, &old_digest)) continue;
        // The cached hash may be stale; never overwrite a copy that changed
        // on disk since the last scan.
        const current_digest = files.digestAbsolute(
            gpa,
            io,
            other.path,
            .limited(files.max_file_bytes),
        ) catch {
            outcome.failed += 1;
            continue;
        };
        if (!std.mem.eql(u8, &current_digest, &old_digest)) {
            if (mode == .apply) other.digest = current_digest;
            outcome.diverged += 1;
            continue;
        }
        switch (mode) {
            .apply => {
                files.writeAllAbsolute(io, other.path, content) catch {
                    outcome.failed += 1;
                    continue;
                };
                other.digest = new_digest;
            },
            .dry_run => {},
        }
        outcome.synced += 1;
    }
    switch (mode) {
        .apply => {
            entry.digest = new_digest;
            try collection.rebuildGroups(gpa);
        },
        .dry_run => {},
    }
    return outcome;
}

fn hashOrKeep(gpa: Allocator, io: Io, path: []const u8, fallback: files.Digest) files.Digest {
    const content = files.readAllAbsolute(gpa, io, path, .limited(files.max_file_bytes)) catch
        return fallback;
    defer gpa.free(content);
    return files.digest(content);
}

test parse {
    const gpa = std.testing.allocator;
    var command = try parse(gpa, "nvim");
    defer command.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), command.argv.len);
    try std.testing.expectEqualStrings("nvim", command.argv[0]);
}

test "parse keeps quoted arguments together" {
    const gpa = std.testing.allocator;
    var command = try parse(gpa, "code --wait --user-data-dir '/tmp/a b' \"two words\"");
    defer command.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), command.argv.len);
    try std.testing.expectEqualStrings("code", command.argv[0]);
    try std.testing.expectEqualStrings("--user-data-dir", command.argv[2]);
    try std.testing.expectEqualStrings("/tmp/a b", command.argv[3]);
    try std.testing.expectEqualStrings("two words", command.argv[4]);
}

test "parse frees everything on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkParse, .{
        "code --wait --user-data-dir '/tmp/a b'",
    });
}

fn checkParse(gpa: Allocator, text: []const u8) !void {
    var command = try parse(gpa, text);
    command.deinit(gpa);
}

test "parse rejects an unterminated quote" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidQuoting, parse(gpa, "nvim 'oops"));
}

test "parse rejects an empty command" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.EmptyCommand, parse(gpa, "   "));
}

/// Finds the entry whose path ends with `suffix`. Test helper: every caller
/// passes a suffix that matches exactly one entry.
fn entryIndexOf(collection: *const scan.Collection, suffix: []const u8) usize {
    for (collection.entries.items, 0..) |entry, index| {
        if (std.mem.endsWith(u8, entry.path, suffix)) return index;
    }
    unreachable; // callers pass a suffix that always matches
}

test "applyEdit writes the new content to every matching copy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |sub_path| try tmp.dir.createDirPath(io, sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/AGENTS.md", .data = "old" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var collection = try scan.scan(gpa, io, root);
    defer collection.deinit(gpa);

    // The edited file already holds the new content: the editor wrote it, and
    // in the sync flow the file is the source.
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "new" });

    const new_digest = files.digest("new");
    const outcome = try applyEdit(
        gpa,
        io,
        &collection,
        entryIndexOf(&collection, "a/AGENTS.md"),
        files.digest("old"),
        "new",
        new_digest,
    );

    try std.testing.expect(outcome.editor_ok);
    try std.testing.expect(outcome.changed);
    try std.testing.expectEqual(@as(usize, 2), outcome.synced);
    try std.testing.expectEqual(@as(usize, 0), outcome.diverged);
    try std.testing.expectEqual(@as(usize, 0), outcome.failed);
    for ([_][]const u8{ "a/AGENTS.md", "b/AGENTS.md", "c/AGENTS.md" }) |sub_path| {
        const content = try tmp.dir.readFileAlloc(io, sub_path, gpa, .limited(1024));
        defer gpa.free(content);
        try std.testing.expectEqualStrings("new", content);
    }
    try std.testing.expectEqual(@as(usize, 1), collection.groups.items.len);
    try std.testing.expectEqual(@as(usize, 3), collection.groups.items[0].count);
    for (collection.entries.items) |entry| {
        try std.testing.expectEqual(new_digest, entry.digest);
    }
}

test "applyEdit skips a copy that changed on disk" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |sub_path| try tmp.dir.createDirPath(io, sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/AGENTS.md", .data = "old" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var collection = try scan.scan(gpa, io, root);
    defer collection.deinit(gpa);

    // Diverge b after the scan; it must be skipped, never clobbered.
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "drift" });

    const outcome = try applyEdit(
        gpa,
        io,
        &collection,
        entryIndexOf(&collection, "a/AGENTS.md"),
        files.digest("old"),
        "new",
        files.digest("new"),
    );

    try std.testing.expectEqual(@as(usize, 1), outcome.synced);
    try std.testing.expectEqual(@as(usize, 1), outcome.diverged);
    try std.testing.expectEqual(@as(usize, 0), outcome.failed);
    const b = try tmp.dir.readFileAlloc(io, "b/AGENTS.md", gpa, .limited(1024));
    defer gpa.free(b);
    try std.testing.expectEqualStrings("drift", b);
    const c = try tmp.dir.readFileAlloc(io, "c/AGENTS.md", gpa, .limited(1024));
    defer gpa.free(c);
    try std.testing.expectEqualStrings("new", c);
    // The edit spans a and c; the drifted b stands alone.
    try std.testing.expectEqual(@as(usize, 2), collection.groups.items.len);
}

test "previewEdit reports changes without writing or mutating the collection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |sub_path| try tmp.dir.createDirPath(io, sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/AGENTS.md", .data = "drift" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var collection = try scan.scan(gpa, io, root);
    defer collection.deinit(gpa);

    const old_digest = files.digest("old");
    const new_digest = files.digest("new");
    const outcome = try previewEdit(
        gpa,
        io,
        &collection,
        entryIndexOf(&collection, "a/AGENTS.md"),
        old_digest,
        "new",
        new_digest,
    );

    try std.testing.expectEqual(@as(usize, 1), outcome.synced);
    try std.testing.expectEqual(@as(usize, 0), outcome.diverged);
    try std.testing.expectEqual(@as(usize, 0), outcome.failed);
    const b = try tmp.dir.readFileAlloc(io, "b/AGENTS.md", gpa, .limited(1024));
    defer gpa.free(b);
    try std.testing.expectEqualStrings("old", b);
    const entry = collection.entries.items[entryIndexOf(&collection, "a/AGENTS.md")];
    try std.testing.expectEqual(old_digest, entry.digest);
}

test "applyEdit counts a vanished copy as failed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |sub_path| try tmp.dir.createDirPath(io, sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/AGENTS.md", .data = "old" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var collection = try scan.scan(gpa, io, root);
    defer collection.deinit(gpa);

    try tmp.dir.deleteFile(io, "c/AGENTS.md");

    const outcome = try applyEdit(
        gpa,
        io,
        &collection,
        entryIndexOf(&collection, "a/AGENTS.md"),
        files.digest("old"),
        "new",
        files.digest("new"),
    );

    try std.testing.expectEqual(@as(usize, 1), outcome.synced);
    try std.testing.expectEqual(@as(usize, 0), outcome.diverged);
    try std.testing.expectEqual(@as(usize, 1), outcome.failed);
    const b = try tmp.dir.readFileAlloc(io, "b/AGENTS.md", gpa, .limited(1024));
    defer gpa.free(b);
    try std.testing.expectEqualStrings("new", b);
}
