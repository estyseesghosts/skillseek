//! Non-interactive subcommands: list, groups, status and sync.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const editor_mod = @import("editor.zig");
const files = @import("files.zig");
const scan = @import("scan.zig");

const usage =
    \\Usage:
    \\  skillseek list [--json] [roots...]
    \\  skillseek groups [--json] [roots...]
    \\  skillseek status [roots...]
    \\  skillseek sync <path> [--dry-run] [roots...]
    \\
    \\Roots default to .; list and groups accept --json.
    \\
;

pub const Command = enum { list, groups, status, sync };

/// Returns the subcommand `arg` names, or null when `arg` is a root path for
/// the TUI.
pub fn commandFor(arg: []const u8) ?Command {
    if (std.mem.eql(u8, arg, "list")) return .list;
    if (std.mem.eql(u8, arg, "groups")) return .groups;
    if (std.mem.eql(u8, arg, "status")) return .status;
    if (std.mem.eql(u8, arg, "sync")) return .sync;
    return null;
}

/// Runs a subcommand and returns its exit code. Output goes to stdout through
/// a buffered writer and is flushed before returning.
pub fn run(
    gpa: Allocator,
    io: Io,
    command: Command,
    args: []const []const u8,
) !u8 {
    var out_buffer: [8192]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    var err_buffer: [4096]u8 = undefined;
    var err_file: Io.File.Writer = .init(.stderr(), io, &err_buffer);

    const code = execute(gpa, io, command, args, &out_file.interface, &err_file.interface) catch |err| {
        // Best effort: flush anything already written before reporting the
        // error that ended the command.
        out_file.interface.flush() catch {};
        err_file.interface.flush() catch {};
        return err;
    };
    try out_file.interface.flush();
    try err_file.interface.flush();
    return code;
}

const Problem = union(enum) {
    unknown_option: []const u8,
    option_not_allowed: []const u8,
    missing_path,
};

const ParsedArgs = struct {
    roots: std.ArrayList([]const u8) = .empty,
    path: ?[]const u8 = null,
    json: bool = false,
    dry_run: bool = false,
    help: bool = false,
    problem: ?Problem = null,

    fn deinit(self: *ParsedArgs, gpa: Allocator) void {
        self.roots.deinit(gpa);
    }
};

fn parseScanArgs(
    gpa: Allocator,
    args: []const []const u8,
    allow_json: bool,
) Allocator.Error!ParsedArgs {
    var parsed: ParsedArgs = .{};
    errdefer parsed.deinit(gpa);
    var options = true;
    for (args) |arg| {
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                parsed.help = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--json")) {
                if (allow_json) {
                    parsed.json = true;
                    continue;
                }
                parsed.problem = .{ .option_not_allowed = arg };
                return parsed;
            }
            parsed.problem = .{ .unknown_option = arg };
            return parsed;
        }
        try parsed.roots.append(gpa, arg);
    }
    return parsed;
}

fn parseSyncArgs(gpa: Allocator, args: []const []const u8) Allocator.Error!ParsedArgs {
    var parsed: ParsedArgs = .{};
    errdefer parsed.deinit(gpa);
    var options = true;
    for (args) |arg| {
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                parsed.help = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--dry-run")) {
                parsed.dry_run = true;
                continue;
            }
            parsed.problem = .{ .unknown_option = arg };
            return parsed;
        }
        if (parsed.path == null) {
            parsed.path = arg;
        } else {
            try parsed.roots.append(gpa, arg);
        }
    }
    if (!parsed.help and parsed.path == null) parsed.problem = .missing_path;
    return parsed;
}

fn reportProblem(command: Command, problem: Problem, err: *Io.Writer) !void {
    switch (problem) {
        .unknown_option => |arg| try err.print("skillseek: unknown option '{s}'\n", .{arg}),
        .option_not_allowed => |arg| try err.print(
            "skillseek: option '{s}' is not valid for {s}\n",
            .{ arg, @tagName(command) },
        ),
        .missing_path => try err.writeAll("skillseek: sync needs a file path\n"),
    }
    try err.writeAll("Run 'skillseek --help' for usage.\n");
}

fn execute(
    gpa: Allocator,
    io: Io,
    command: Command,
    args: []const []const u8,
    out: *Io.Writer,
    err: *Io.Writer,
) !u8 {
    var parsed = switch (command) {
        .list, .groups, .status => try parseScanArgs(gpa, args, command != .status),
        .sync => try parseSyncArgs(gpa, args),
    };
    defer parsed.deinit(gpa);

    if (parsed.problem) |problem| {
        try reportProblem(command, problem, err);
        return 1;
    }
    if (parsed.help) {
        try out.writeAll(usage);
        return 0;
    }

    const default_roots = [_][]const u8{"."};
    const roots: []const []const u8 = if (parsed.roots.items.len == 0)
        &default_roots
    else
        parsed.roots.items;

    switch (command) {
        .list, .groups, .status => {
            var collection = try scan.scanAll(gpa, io, roots);
            defer collection.deinit(gpa);
            switch (command) {
                .list => {
                    if (parsed.json) {
                        try writeJsonDocument(&collection, out);
                    } else {
                        try writeHumanList(&collection, out);
                    }
                },
                .groups => {
                    if (parsed.json) {
                        try writeJsonDocument(&collection, out);
                    } else {
                        try writeHumanGroups(gpa, &collection, out);
                    }
                },
                .status => return writeStatus(gpa, &collection, out),
                .sync => unreachable, // handled by the branch below
            }
            return 0;
        },
        .sync => return runSync(gpa, io, parsed.path.?, roots, parsed.dry_run, out, err),
    }
}

fn writeHumanList(collection: *const scan.Collection, out: *Io.Writer) !void {
    for (collection.entries.items) |entry| {
        try out.print("{s}\n", .{entry.path});
    }
}

fn writeJsonDocument(collection: *const scan.Collection, out: *Io.Writer) !void {
    var json: std.json.Stringify = .{
        .writer = out,
        .options = .{ .whitespace = .indent_2 },
    };
    try json.beginObject();

    try json.objectField("roots");
    try json.beginArray();
    for (collection.roots.items) |root| try json.write(root);
    try json.endArray();

    try json.objectField("skipped");
    try json.write(collection.skipped);

    try json.objectField("files");
    try json.beginArray();
    for (collection.entries.items) |entry| {
        const hex = std.fmt.bytesToHex(entry.digest, .lower);
        try json.beginObject();
        try json.objectField("path");
        try json.write(entry.path);
        try json.objectField("name");
        try json.write(entry.name);
        try json.objectField("digest");
        try json.write(hex[0..]);
        try json.objectField("group");
        try json.write(entry.group);
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("groups");
    try json.beginArray();
    for (collection.groups.items) |group| {
        const hex = std.fmt.bytesToHex(group.digest, .lower);
        try json.beginObject();
        try json.objectField("name");
        try json.write(group.name);
        try json.objectField("digest");
        try json.write(hex[0..]);
        try json.objectField("count");
        try json.write(group.count);
        try json.endObject();
    }
    try json.endArray();

    try json.endObject();
    try out.writeByte('\n');
}

fn groupMembers(
    gpa: Allocator,
    collection: *const scan.Collection,
) Allocator.Error![]std.ArrayList(usize) {
    const members = try gpa.alloc(std.ArrayList(usize), collection.groups.items.len);
    for (members) |*list| list.* = .empty;
    errdefer {
        for (members) |*list| list.deinit(gpa);
        gpa.free(members);
    }
    for (collection.entries.items, 0..) |entry, index| {
        try members[entry.group].append(gpa, index);
    }
    return members;
}

fn freeGroupMembers(gpa: Allocator, members: []std.ArrayList(usize)) void {
    for (members) |*list| list.deinit(gpa);
    gpa.free(members);
}

fn writeHumanGroups(gpa: Allocator, collection: *const scan.Collection, out: *Io.Writer) !void {
    const members = try groupMembers(gpa, collection);
    defer freeGroupMembers(gpa, members);

    for (collection.groups.items, 0..) |group, index| {
        if (index > 0) try out.writeByte('\n');
        const hex = std.fmt.bytesToHex(group.digest, .lower);
        try out.print("{s}  {s}  x{d}\n", .{ group.name, hex, group.count });
        for (members[index].items) |entry_index| {
            try out.print("  {s}\n", .{collection.entries.items[entry_index].path});
        }
    }
}

fn writeStatus(gpa: Allocator, collection: *const scan.Collection, out: *Io.Writer) !u8 {
    const members = try groupMembers(gpa, collection);
    defer freeGroupMembers(gpa, members);

    const order = try gpa.alloc(usize, collection.groups.items.len);
    defer gpa.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order, collection.groups.items, groupIndexLessThan);

    var printed = false;
    var start: usize = 0;
    while (start < order.len) {
        const name = collection.groups.items[order[start]].name;
        var end = start + 1;
        while (end < order.len and std.mem.eql(
            u8,
            collection.groups.items[order[end]].name,
            name,
        )) : (end += 1) {}
        if (end - start > 1) {
            if (printed) try out.writeByte('\n');
            printed = true;
            try writeStatusName(collection, members, order[start..end], out);
        }
        start = end;
    }

    if (!printed) try out.writeAll("no drift\n");
    return if (printed) 2 else 0;
}

fn groupIndexLessThan(groups: []const scan.Group, a: usize, b: usize) bool {
    const order = std.mem.order(u8, groups[a].name, groups[b].name);
    if (order == .lt) return true;
    if (order == .gt) return false;
    return std.mem.lessThan(u8, &groups[a].digest, &groups[b].digest);
}

fn writeStatusName(
    collection: *const scan.Collection,
    members: []const std.ArrayList(usize),
    order: []const usize,
    out: *Io.Writer,
) !void {
    const name = collection.groups.items[order[0]].name;
    try out.print("{s}: {d} versions\n", .{ name, order.len });
    for (order) |group_index| {
        const group = collection.groups.items[group_index];
        const hex = std.fmt.bytesToHex(group.digest, .lower);
        try out.print("  {s}  x{d}\n", .{ hex, group.count });
        for (members[group_index].items) |entry_index| {
            try out.print("    {s}\n", .{collection.entries.items[entry_index].path});
        }
    }
}

fn resolvePath(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(gpa, &.{path});
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    return std.fs.path.resolve(gpa, &.{ cwd, path });
}

fn findEntry(collection: *const scan.Collection, path: []const u8) ?usize {
    for (collection.entries.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.path, path)) return index;
    }
    return null;
}

fn runSync(
    gpa: Allocator,
    io: Io,
    path: []const u8,
    roots: []const []const u8,
    dry_run: bool,
    out: *Io.Writer,
    err: *Io.Writer,
) !u8 {
    const target = try resolvePath(gpa, io, path);
    defer gpa.free(target);

    var collection = try scan.scanAll(gpa, io, roots);
    defer collection.deinit(gpa);

    const entry_index = findEntry(&collection, target) orelse {
        try err.print("skillseek: {s} is not a scanned target\n", .{target});
        return 1;
    };
    const entry = &collection.entries.items[entry_index];

    const content = files.readAllAbsolute(gpa, io, entry.path, .limited(files.max_file_bytes)) catch |problem| {
        try err.print("skillseek: cannot read {s}: {t}\n", .{ entry.path, problem });
        return 1;
    };
    defer gpa.free(content);
    const fresh_digest = files.digest(content);
    const old_digest = entry.digest;

    const outcome = if (dry_run)
        try editor_mod.previewEdit(gpa, io, &collection, entry_index, old_digest, content, fresh_digest)
    else
        try editor_mod.applyEdit(gpa, io, &collection, entry_index, old_digest, content, fresh_digest);

    try writeSyncOutcome(out, target, outcome, dry_run);
    return if (outcome.diverged > 0 or outcome.failed > 0) 1 else 0;
}

fn writeSyncOutcome(
    out: *Io.Writer,
    target: []const u8,
    outcome: editor_mod.Outcome,
    dry_run: bool,
) !void {
    if (outcome.synced == 0 and outcome.diverged == 0 and outcome.failed == 0) {
        try out.print("nothing to sync for {s}\n", .{target});
        return;
    }
    const verb = if (dry_run) "would sync" else "synced";
    try out.print("{s} {d} copies of {s}", .{ verb, outcome.synced, target });
    if (outcome.diverged > 0) try out.print(", {d} changed on disk", .{outcome.diverged});
    if (outcome.failed > 0) try out.print(", {d} failed", .{outcome.failed});
    try out.writeByte('\n');
}

fn makeFixture(tmp: *std.testing.TmpDir, gpa: Allocator, io: Io) ![:0]u8 {
    for ([_][]const u8{ "a", "b", "c" }) |sub_path| try tmp.dir.createDirPath(io, sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/AGENTS.md", .data = "other" });
    return tmp.dir.realPathFileAlloc(io, ".", gpa);
}

const digest_same = "83fe82573ab536cf20caf1c78e9801a7debeb96a7f369637f438bb12c0e8021f";
const digest_other = "3f796163ebf94718de1cd7582655c012f995c06f1e6970ea2bdc15bcd88a324a";

test commandFor {
    try std.testing.expectEqual(Command.list, commandFor("list").?);
    try std.testing.expectEqual(Command.groups, commandFor("groups").?);
    try std.testing.expectEqual(Command.status, commandFor("status").?);
    try std.testing.expectEqual(Command.sync, commandFor("sync").?);
    try std.testing.expect(commandFor("LIST") == null);
    try std.testing.expect(commandFor("look") == null);
}

test "parseScanArgs collects roots and flags" {
    const gpa = std.testing.allocator;
    var parsed = try parseScanArgs(gpa, &.{ "one", "--json", "two" }, true);
    defer parsed.deinit(gpa);
    try std.testing.expect(parsed.json);
    try std.testing.expect(parsed.problem == null);
    try std.testing.expectEqual(@as(usize, 2), parsed.roots.items.len);
    try std.testing.expectEqualStrings("one", parsed.roots.items[0]);
    try std.testing.expectEqualStrings("two", parsed.roots.items[1]);
}

test "parseScanArgs rejects options outside the command" {
    const gpa = std.testing.allocator;
    var parsed = try parseScanArgs(gpa, &.{"--json"}, false);
    defer parsed.deinit(gpa);
    try std.testing.expectEqualStrings("--json", parsed.problem.?.option_not_allowed);
}

test "parseSyncArgs accepts a path, roots and --dry-run" {
    const gpa = std.testing.allocator;
    var parsed = try parseSyncArgs(gpa, &.{ "--dry-run", "file", "root-a", "root-b" });
    defer parsed.deinit(gpa);
    try std.testing.expect(parsed.dry_run);
    try std.testing.expectEqualStrings("file", parsed.path.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.roots.items.len);
}

test "parseSyncArgs honors -- before option-like paths" {
    const gpa = std.testing.allocator;
    var parsed = try parseSyncArgs(gpa, &.{ "--", "--dry-run" });
    defer parsed.deinit(gpa);
    try std.testing.expect(!parsed.dry_run);
    try std.testing.expectEqualStrings("--dry-run", parsed.path.?);
}

test "parseSyncArgs requires a path" {
    const gpa = std.testing.allocator;
    var parsed = try parseSyncArgs(gpa, &.{"--dry-run"});
    defer parsed.deinit(gpa);
    try std.testing.expect(parsed.problem.? == .missing_path);
}

test "list prints one absolute path per line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const code = try execute(gpa, io, .list, &.{root}, &out.writer, &err.writer);

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(usize, 0), err.written().len);
    const expected = try std.fmt.allocPrint(
        gpa,
        "{s}/a/AGENTS.md\n{s}/b/AGENTS.md\n{s}/c/AGENTS.md\n",
        .{ root, root, root },
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "groups prints one block per group with its members" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const code = try execute(gpa, io, .groups, &.{root}, &out.writer, &err.writer);

    try std.testing.expectEqual(@as(u8, 0), code);
    const expected = try std.fmt.allocPrint(
        gpa,
        "AGENTS.md  " ++ digest_same ++ "  x2\n" ++
            "  {s}/a/AGENTS.md\n" ++
            "  {s}/b/AGENTS.md\n" ++
            "\n" ++
            "AGENTS.md  " ++ digest_other ++ "  x1\n" ++
            "  {s}/c/AGENTS.md\n",
        .{ root, root, root },
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "list --json emits the canonical document" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const code = try execute(gpa, io, .list, &.{ "--json", root }, &out.writer, &err.writer);

    try std.testing.expectEqual(@as(u8, 0), code);
    const expected = try std.fmt.allocPrint(
        gpa,
        \\{{
        \\  "roots": [
        \\    "{s}"
        \\  ],
        \\  "skipped": 0,
        \\  "files": [
        \\    {{
        \\      "path": "{s}/a/AGENTS.md",
        \\      "name": "AGENTS.md",
        \\      "digest": "{s}",
        \\      "group": 0
        \\    }},
        \\    {{
        \\      "path": "{s}/b/AGENTS.md",
        \\      "name": "AGENTS.md",
        \\      "digest": "{s}",
        \\      "group": 0
        \\    }},
        \\    {{
        \\      "path": "{s}/c/AGENTS.md",
        \\      "name": "AGENTS.md",
        \\      "digest": "{s}",
        \\      "group": 1
        \\    }}
        \\  ],
        \\  "groups": [
        \\    {{
        \\      "name": "AGENTS.md",
        \\      "digest": "{s}",
        \\      "count": 2
        \\    }},
        \\    {{
        \\      "name": "AGENTS.md",
        \\      "digest": "{s}",
        \\      "count": 1
        \\    }}
        \\  ]
        \\}}
        \\
    ,
        .{
            root,
            root,
            digest_same,
            root,
            digest_same,
            root,
            digest_other,
            digest_same,
            digest_other,
        },
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "groups --json emits the canonical document" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);

    var list_out: Io.Writer.Allocating = .init(gpa);
    defer list_out.deinit();
    var groups_out: Io.Writer.Allocating = .init(gpa);
    defer groups_out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    try std.testing.expectEqual(
        @as(u8, 0),
        try execute(gpa, io, .list, &.{ "--json", root }, &list_out.writer, &err.writer),
    );
    try std.testing.expectEqual(
        @as(u8, 0),
        try execute(gpa, io, .groups, &.{ "--json", root }, &groups_out.writer, &err.writer),
    );
    try std.testing.expectEqualStrings(list_out.written(), groups_out.written());
}

test "status reports drift with exit code 2" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const code = try execute(gpa, io, .status, &.{root}, &out.writer, &err.writer);

    try std.testing.expectEqual(@as(u8, 2), code);
    const expected = try std.fmt.allocPrint(
        gpa,
        "AGENTS.md: 2 versions\n" ++
            "  " ++ digest_other ++ "  x1\n" ++
            "    {s}/c/AGENTS.md\n" ++
            "  " ++ digest_same ++ "  x2\n" ++
            "    {s}/a/AGENTS.md\n" ++
            "    {s}/b/AGENTS.md\n",
        .{ root, root, root },
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "status exits 0 without drift" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/AGENTS.md", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/AGENTS.md", .data = "same" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const code = try execute(gpa, io, .status, &.{root}, &out.writer, &err.writer);

    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings("no drift\n", out.written());
}

test "sync and dry-run report identical copies" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);
    const target = try std.fs.path.join(gpa, &.{ root, "a/AGENTS.md" });
    defer gpa.free(target);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const dry_code = try execute(
        gpa,
        io,
        .sync,
        &.{ "--dry-run", target, root },
        &out.writer,
        &err.writer,
    );
    try std.testing.expectEqual(@as(u8, 0), dry_code);
    const dry_expected = try std.fmt.allocPrint(
        gpa,
        "would sync 1 copies of {s}\n",
        .{target},
    );
    defer gpa.free(dry_expected);
    try std.testing.expectEqualStrings(dry_expected, out.written());

    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    const code = try execute(gpa, io, .sync, &.{ target, root }, &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 0), code);
    const expected = try std.fmt.allocPrint(gpa, "synced 1 copies of {s}\n", .{target});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());

    const b = try tmp.dir.readFileAlloc(io, "b/AGENTS.md", gpa, .limited(1024));
    defer gpa.free(b);
    try std.testing.expectEqualStrings("same", b);
}

test "sync rejects a path the scanner did not find" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);
    const missing = try std.fs.path.join(gpa, &.{ root, "nope" });
    defer gpa.free(missing);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const code = try execute(gpa, io, .sync, &.{ missing, root }, &out.writer, &err.writer);

    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    const expected = try std.fmt.allocPrint(
        gpa,
        "skillseek: {s} is not a scanned target\n",
        .{missing},
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, err.written());
}

test "invalid options exit 1 and explain the problem" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();

    try std.testing.expectEqual(
        @as(u8, 1),
        try execute(gpa, io, .list, &.{"--bogus"}, &out.writer, &err.writer),
    );
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expectEqualStrings(
        "skillseek: unknown option '--bogus'\nRun 'skillseek --help' for usage.\n",
        err.written(),
    );

    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(
        @as(u8, 1),
        try execute(gpa, io, .status, &.{"--json"}, &out.writer, &err.writer),
    );
    try std.testing.expectEqualStrings(
        "skillseek: option '--json' is not valid for status\n" ++
            "Run 'skillseek --help' for usage.\n",
        err.written(),
    );

    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    try std.testing.expectEqual(
        @as(u8, 1),
        try execute(gpa, io, .sync, &.{}, &out.writer, &err.writer),
    );
    try std.testing.expectEqualStrings(
        "skillseek: sync needs a file path\nRun 'skillseek --help' for usage.\n",
        err.written(),
    );
}

test "parseScanArgs frees its roots on allocation failure" {
    const args = [_][]const u8{ "a", "b", "c", "d" };
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkParseScanArgs,
        .{&args},
    );
}

fn checkParseScanArgs(gpa: Allocator, args: []const []const u8) !void {
    var parsed = try parseScanArgs(gpa, args, true);
    parsed.deinit(gpa);
}

test "groupMembers frees on allocation failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeFixture(&tmp, gpa, io);
    defer gpa.free(root);
    var collection = try scan.scanAll(gpa, io, &.{root});
    defer collection.deinit(gpa);

    try std.testing.checkAllAllocationFailures(
        gpa,
        checkGroupMembers,
        .{&collection},
    );
}

fn checkGroupMembers(gpa: Allocator, collection: *const scan.Collection) !void {
    const members = try groupMembers(gpa, collection);
    freeGroupMembers(gpa, members);
}
