//! Full-screen terminal picker for scanned files.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const editor_mod = @import("editor.zig");
const scan = @import("scan.zig");
const tree = @import("tree.zig");

comptime {
    switch (builtin.os.tag) {
        .windows, .wasi => @compileError("skillseek's terminal UI needs a POSIX terminal"),
        else => {},
    }
}

/// Wider terminals are only filled this far; it keeps line buffers bounded.
const max_render_width = 1024;

const enter_sequence = "\x1b[?1049h\x1b[?25l\x1b[H";
const leave_sequence = "\x1b[?25h\x1b[?1049l";

const Style = enum { plain, bold, dim, selected };

const Action = enum {
    none,
    quit,
    up,
    down,
    page_up,
    page_down,
    home,
    end,
    edit,
    expand,
    collapse,
    rescan,
};

const Key = union(enum) {
    char: u8,
    up,
    down,
    left,
    right,
    page_up,
    page_down,
    home,
    end,
    enter,
    escape,
    unknown,
};

const View = struct {
    /// First row shown in the tree viewport.
    top: usize = 0,
    /// Rows the tree viewport can show.
    height: usize = 1,
};

/// The tree plus the state that decides which of its rows are visible.
const Display = struct {
    tree: tree.Tree,
    /// One flag per tree node. Directories start collapsed.
    expanded: std.ArrayList(bool) = .empty,
    rows: std.ArrayList(tree.Row) = .empty,

    fn deinit(self: *Display, gpa: Allocator) void {
        self.rows.deinit(gpa);
        self.expanded.deinit(gpa);
        self.tree.deinit(gpa);
        self.* = undefined;
    }
};

/// Opens the picker and blocks until the user quits.
///
/// `collection` is updated in place after every edit or rescan.
/// Requires a terminal on stdin and stdout.
pub fn run(
    gpa: Allocator,
    io: Io,
    collection: *scan.Collection,
    environ_map: *const std.process.Environ.Map,
) !void {
    if (!try Io.File.stdin().isTty(io)) return error.NotATerminal;
    if (!try Io.File.stdout().isTty(io)) return error.NotATerminal;

    var editor_command = try editor_mod.Command.resolve(gpa, environ_map);
    defer editor_command.deinit(gpa);

    var display = try buildDisplay(gpa, collection);
    defer display.deinit(gpa);
    var selected: usize = firstFileRow(display.rows.items) orelse 0;
    var view: View = .{};
    var status: std.ArrayList(u8) = .empty;
    defer status.deinit(gpa);

    const original_termios = try std.posix.tcgetattr(std.posix.STDIN_FILENO);
    var terminal = try Terminal.enter(io, original_termios);
    defer terminal.leave(io);

    while (true) {
        const selected_row = selectedRow(display.rows.items, selected);
        try render(io, collection, display.rows.items, selected_row, &view, status.items);

        const action = actionOf(try readKey());
        switch (action) {
            .none => {},
            .quit => return,
            .up => selected -|= 1,
            .down => {
                if (display.rows.items.len > 0) {
                    selected = @min(selected + 1, display.rows.items.len - 1);
                }
            },
            .page_up => selected -|= view.height,
            .page_down => {
                if (display.rows.items.len > 0) {
                    selected = @min(selected + view.height, display.rows.items.len - 1);
                }
            },
            .home => selected = 0,
            .end => {
                if (display.rows.items.len > 0) selected = display.rows.items.len - 1;
            },
            .expand, .collapse => {
                const row_index = selectedRow(display.rows.items, selected) orelse continue;
                switch (display.rows.items[row_index]) {
                    .dir => |dir| {
                        const want = action == .expand;
                        if (display.expanded.items[dir.node] != want) {
                            display.expanded.items[dir.node] = want;
                            try refreshRows(gpa, &display, collection);
                            selected = row_index;
                        }
                    },
                    .file => {},
                }
            },
            .edit => {
                const row_index = selectedRow(display.rows.items, selected) orelse continue;
                switch (display.rows.items[row_index]) {
                    .dir => |dir| {
                        display.expanded.items[dir.node] = !display.expanded.items[dir.node];
                        try refreshRows(gpa, &display, collection);
                        selected = row_index;
                    },
                    .file => |file| {
                        const entry_index = file.entry;
                        terminal.leave(io);
                        const result = editor_mod.editEntry(
                            gpa,
                            io,
                            collection,
                            entry_index,
                            editor_command.argv,
                        );
                        terminal = try Terminal.enter(io, original_termios);
                        if (result) |outcome| {
                            try reportEdit(gpa, &status, outcome);
                        } else |err| {
                            try setStatus(gpa, &status, "edit failed: {t}", .{err});
                        }
                        try refreshRows(gpa, &display, collection);
                        selected = rowForEntry(
                            display.rows.items,
                            collection.entries.items,
                            entry_index,
                        ) orelse @min(row_index, display.rows.items.len -| 1);
                    },
                }
            },
            .rescan => {
                // The TUI always runs on a single root, so the first root
                // is the whole tree.
                var fresh_collection = scan.scan(gpa, io, collection.roots.items[0]) catch |err| {
                    try setStatus(gpa, &status, "rescan failed: {t}", .{err});
                    continue;
                };
                const fresh_display = buildDisplay(gpa, &fresh_collection) catch |err| {
                    fresh_collection.deinit(gpa);
                    try setStatus(gpa, &status, "rescan failed: {t}", .{err});
                    continue;
                };
                display.deinit(gpa);
                collection.deinit(gpa);
                collection.* = fresh_collection;
                display = fresh_display;
                selected = firstFileRow(display.rows.items) orelse 0;
                view = .{};
                try setStatus(gpa, &status, "rescanned: {d} files, {d} copies", .{
                    collection.groups.items.len,
                    collection.entries.items.len,
                });
            },
        }
    }
}

fn buildDisplay(gpa: Allocator, collection: *const scan.Collection) !Display {
    var display: Display = .{ .tree = try tree.Tree.build(gpa, collection.entries.items) };
    errdefer display.tree.deinit(gpa);
    try display.expanded.resize(gpa, display.tree.nodes.items.len);
    @memset(display.expanded.items, false);
    errdefer display.expanded.deinit(gpa);
    display.rows = try display.tree.flatten(gpa, display.expanded.items);
    errdefer display.rows.deinit(gpa);
    try compactDuplicates(
        gpa,
        &display.rows,
        collection.entries.items,
        collection.groups.items.len,
    );
    return display;
}

/// Re-flattens the rows after an edit, when grouping may have changed.
fn refreshRows(gpa: Allocator, display: *Display, collection: *const scan.Collection) !void {
    var fresh = try display.tree.flatten(gpa, display.expanded.items);
    errdefer fresh.deinit(gpa);
    try compactDuplicates(gpa, &fresh, collection.entries.items, collection.groups.items.len);
    display.rows.deinit(gpa);
    display.rows = fresh;
}

/// Drops every file row whose group is already shown earlier in the list.
///
/// All copies of a group stay in the collection; only the listing is reduced,
/// so editing the visible copy still updates every one of them.
fn compactDuplicates(
    gpa: Allocator,
    rows: *std.ArrayList(tree.Row),
    entries: []const scan.Entry,
    group_count: usize,
) !void {
    if (group_count == 0) return;
    const seen = try gpa.alloc(bool, group_count);
    defer gpa.free(seen);
    @memset(seen, false);

    var write: usize = 0;
    for (rows.items) |row| {
        switch (row) {
            .file => |file| {
                const group = entries[file.entry].group;
                if (seen[group]) continue;
                seen[group] = true;
            },
            .dir => {},
        }
        rows.items[write] = row;
        write += 1;
    }
    rows.items.len = write;
}

fn selectedRow(rows: []const tree.Row, selected: usize) ?usize {
    if (rows.len == 0) return null;
    return @min(selected, rows.len - 1);
}

fn firstFileRow(rows: []const tree.Row) ?usize {
    for (rows, 0..) |row, index| {
        switch (row) {
            .file => return index,
            .dir => {},
        }
    }
    return null;
}

/// Finds the row showing `entry_index`, or another row of the same group.
fn rowForEntry(rows: []const tree.Row, entries: []const scan.Entry, entry_index: usize) ?usize {
    for (rows, 0..) |row, index| {
        switch (row) {
            .file => |file| if (file.entry == entry_index) return index,
            .dir => {},
        }
    }
    const group = entries[entry_index].group;
    for (rows, 0..) |row, index| {
        switch (row) {
            .file => |file| if (entries[file.entry].group == group) return index,
            .dir => {},
        }
    }
    return null;
}

fn reportEdit(gpa: Allocator, status: *std.ArrayList(u8), outcome: editor_mod.Outcome) !void {
    if (!outcome.editor_ok) {
        try setStatus(gpa, status, "editor exited with an error; edit not propagated", .{});
    } else if (!outcome.changed) {
        try setStatus(gpa, status, "no changes", .{});
    } else if (outcome.synced == 0 and outcome.diverged == 0 and outcome.failed == 0) {
        try setStatus(gpa, status, "edited; no identical copies to update", .{});
    } else {
        status.clearRetainingCapacity();
        try status.print(gpa, "edited; {d} copies updated", .{outcome.synced});
        if (outcome.diverged > 0) try status.print(gpa, ", {d} changed on disk", .{outcome.diverged});
        if (outcome.failed > 0) try status.print(gpa, ", {d} failed", .{outcome.failed});
    }
}

fn setStatus(
    gpa: Allocator,
    status: *std.ArrayList(u8),
    comptime fmt: []const u8,
    args: anytype,
) !void {
    status.clearRetainingCapacity();
    try status.print(gpa, fmt, args);
}

fn actionOf(key: Key) Action {
    return switch (key) {
        .char => |c| switch (c) {
            'q', 3 => .quit,
            'j' => .down,
            'k' => .up,
            'h' => .collapse,
            'l' => .expand,
            'g' => .home,
            'G' => .end,
            'r' => .rescan,
            '\r', '\n' => .edit,
            else => .none,
        },
        .up => .up,
        .down => .down,
        .left => .collapse,
        .right => .expand,
        .page_up => .page_up,
        .page_down => .page_down,
        .home => .home,
        .end => .end,
        .enter => .edit,
        .escape, .unknown => .none,
    };
}

fn render(
    io: Io,
    collection: *const scan.Collection,
    rows: []const tree.Row,
    selected_row: ?usize,
    view: *View,
    status: []const u8,
) !void {
    const size = windowSize() catch std.posix.winsize{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    const width = @min(@as(usize, size.col), max_render_width);
    const height: usize = size.row;
    if (width < 8 or height < 4) return;

    var buffer: [8192]u8 = undefined;
    var file_writer: Io.File.Writer = .init(.stdout(), io, &buffer);
    const writer = &file_writer.interface;
    try writer.writeAll("\x1b[H");
    var first = true;

    var line_buffer: [4096]u8 = undefined;

    const header = try std.fmt.bufPrint(
        &line_buffer,
        "skillseek  {s}",
        .{truncateToWidth(collection.roots.items[0], width)},
    );
    try writeLine(writer, &first, header, width, .bold);
    const summary = try std.fmt.bufPrint(
        &line_buffer,
        "{d} unique files  {d} copies  {d} skipped",
        .{
            collection.groups.items.len,
            collection.entries.items.len,
            collection.skipped,
        },
    );
    try writeLine(writer, &first, summary, width, .dim);

    const tree_height = height - 4;
    view.height = @max(tree_height, 1);
    if (selected_row) |selected| {
        if (selected < view.top) view.top = selected;
        if (selected >= view.top + view.height) view.top = selected - view.height + 1;
    } else {
        view.top = 0;
    }

    var drawn: usize = 0;
    const end = @min(view.top + view.height, rows.len);
    var row_index = view.top;
    while (row_index < end and drawn < tree_height) : (row_index += 1) {
        const row = rows[row_index];
        const is_selected = selected_row == row_index;
        switch (row) {
            .dir => |dir| {
                var indent_buffer: [512]u8 = undefined;
                const indent = indentSpaces(&indent_buffer, dir.depth);
                const marker = if (dir.expanded) "\u{25be} " else "\u{25b8} ";
                const bullet = if (is_selected) "\u{25cf} " else "";
                const text = try std.fmt.bufPrint(
                    &line_buffer,
                    "{s}{s}{s}{s}/",
                    .{ indent, bullet, marker, truncateToWidth(dir.name, width) },
                );
                const style: Style = if (is_selected) .selected else .bold;
                try writeLine(writer, &first, text, width, style);
            },
            .file => |file| {
                const entry = collection.entries.items[file.entry];
                const group = collection.groups.items[entry.group];
                const hex = std.fmt.bytesToHex(entry.digest, .lower);
                var indent_buffer: [512]u8 = undefined;
                const indent = indentSpaces(&indent_buffer, file.depth);
                const name = truncateToWidth(entry.name, width);
                const bullet = if (is_selected) "\u{25cf} " else "";
                const text = if (group.count > 1)
                    try std.fmt.bufPrint(
                        &line_buffer,
                        "{s}{s}{s}  {s}  x{d}",
                        .{ indent, bullet, name, hex[0..8], group.count },
                    )
                else
                    try std.fmt.bufPrint(
                        &line_buffer,
                        "{s}{s}{s}  {s}",
                        .{ indent, bullet, name, hex[0..8] },
                    );
                const style: Style = if (is_selected) .selected else .plain;
                try writeLine(writer, &first, text, width, style);
            },
        }
        drawn += 1;
    }
    while (drawn < tree_height) : (drawn += 1) {
        try writeLine(writer, &first, "", width, .plain);
    }

    try writeLine(writer, &first, status, width, .plain);
    try writeLine(writer, &first, "j/k move  enter open  h/l fold  r rescan  q quit", width, .dim);
    try writer.flush();
}

fn indentSpaces(buffer: []u8, depth: usize) []const u8 {
    const len = @min(depth * 2, buffer.len);
    @memset(buffer[0..len], ' ');
    return buffer[0..len];
}

fn writeLine(
    writer: *Io.Writer,
    first: *bool,
    text: []const u8,
    width: usize,
    style: Style,
) !void {
    if (!first.*) try writer.writeAll("\r\n");
    first.* = false;
    const shown = truncateToWidth(text, width);
    switch (style) {
        .plain => {},
        .bold => try writer.writeAll("\x1b[1m"),
        .dim => try writer.writeAll("\x1b[2m"),
        .selected => try writer.writeAll("\x1b[41;97m"),
    }
    try writer.writeAll(shown);
    if (style == .selected) {
        var pad = width - displayWidth(shown);
        while (pad > 0) : (pad -= 1) try writer.writeByte(' ');
    }
    if (style != .plain) try writer.writeAll("\x1b[0m");
    try writer.writeAll("\x1b[K");
}

/// Terminal columns `text` occupies, approximated: wide East Asian and
/// emoji codepoints count two, combining marks and zero-width codepoints count
/// zero.
fn displayWidth(text: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) {
            total += 1;
            break;
        }
        const codepoint = std.unicode.utf8Decode(text[i..][0..len]) catch {
            total += 1;
            i += 1;
            continue;
        };
        total += codepointWidth(codepoint);
        i += len;
    }
    return total;
}

/// Returns the longest prefix of `text` that fits in `width` columns.
fn truncateToWidth(text: []const u8, width: usize) []const u8 {
    var used: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) break;
        const codepoint = std.unicode.utf8Decode(text[i..][0..len]) catch {
            if (used + 1 > width) break;
            used += 1;
            i += 1;
            continue;
        };
        const w = codepointWidth(codepoint);
        if (used + w > width) break;
        used += w;
        i += len;
    }
    return text[0..i];
}

/// Approximate column width of a codepoint: zero for combining marks and other
/// zero-width codepoints, two for the common wide East Asian and emoji ranges,
/// one otherwise.
fn codepointWidth(codepoint: u21) usize {
    const zero_width = [_][2]u21{
        .{ 0x0300, 0x036f }, // combining diacritics
        .{ 0x0483, 0x0489 }, // Cyrillic combining marks
        .{ 0x0591, 0x05bd }, // Hebrew marks
        .{ 0x0610, 0x061a }, // Arabic marks
        .{ 0x064b, 0x065f }, // Arabic marks
        .{ 0x0e31, 0x0e3a }, // Thai marks
        .{ 0x1ab0, 0x1aff }, // combining marks extended
        .{ 0x1dc0, 0x1dff }, // combining marks supplement
        .{ 0x200b, 0x200f }, // zero-width space, joiners, direction marks
        .{ 0x20d0, 0x20ff }, // combining marks for symbols
        .{ 0xfe00, 0xfe0f }, // variation selectors
        .{ 0xfe20, 0xfe2f }, // combining half marks
        .{ 0xfeff, 0xfeff }, // zero-width no-break space
    };
    for (zero_width) |range| {
        if (codepoint >= range[0] and codepoint <= range[1]) return 0;
    }
    const wide = [_][2]u21{
        .{ 0x1100, 0x115f }, // Hangul jamo
        .{ 0x2e80, 0x303e }, // CJK radicals and punctuation
        .{ 0x3041, 0x33ff }, // kana and CJK compatibility
        .{ 0x3400, 0x4dbf }, // CJK extension A
        .{ 0x4e00, 0x9fff }, // CJK unified ideographs
        .{ 0xa000, 0xa4cf }, // Yi
        .{ 0xac00, 0xd7a3 }, // Hangul syllables
        .{ 0xf900, 0xfaff }, // CJK compatibility ideographs
        .{ 0xfe10, 0xfe19 }, // vertical forms
        .{ 0xfe30, 0xfe6f }, // CJK compatibility forms
        .{ 0xff00, 0xff60 }, // fullwidth forms
        .{ 0xffe0, 0xffe6 }, // fullwidth signs
        .{ 0x1f300, 0x1f64f }, // emoji
        .{ 0x1f680, 0x1f6ff }, // transport emoji
        .{ 0x1f900, 0x1f9ff }, // supplemental emoji
        .{ 0x20000, 0x2fffd }, // CJK extension B and beyond
        .{ 0x30000, 0x3fffd }, // CJK extension G and beyond
    };
    for (wide) |range| {
        if (codepoint >= range[0] and codepoint <= range[1]) return 2;
    }
    return 1;
}

fn windowSize() !std.posix.winsize {
    // On success ioctl writes every field of the struct.
    var size: std.posix.winsize = undefined;
    const rc = std.posix.system.ioctl(
        std.posix.STDOUT_FILENO,
        std.posix.T.IOCGWINSZ,
        @intFromPtr(&size),
    );
    return switch (std.posix.errno(rc)) {
        .SUCCESS => size,
        else => error.WindowSizeUnavailable,
    };
}

fn readKey() !Key {
    const fd = std.posix.STDIN_FILENO;
    var byte: [1]u8 = undefined;
    if (try std.posix.read(fd, &byte) == 0) return error.EndOfStream;
    return switch (byte[0]) {
        '\r', '\n' => .enter,
        0x1b => readEscape(fd),
        else => .{ .char = byte[0] },
    };
}

fn readEscape(fd: std.posix.fd_t) !Key {
    var poll_fds = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    // A lone Escape key must not block waiting for a sequence that never comes.
    if (try std.posix.poll(&poll_fds, 20) == 0) return .escape;

    var byte: [1]u8 = undefined;
    if (try std.posix.read(fd, &byte) == 0) return .unknown;
    if (byte[0] == 'O') {
        if (try std.posix.read(fd, &byte) == 0) return .unknown;
        return switch (byte[0]) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            else => .unknown,
        };
    }
    if (byte[0] != '[') return .unknown;

    var parameter: u32 = 0;
    var have_parameter = false;
    while (true) {
        if (try std.posix.read(fd, &byte) == 0) return .unknown;
        switch (byte[0]) {
            '0'...'9' => {
                // Saturate: only the small values mapped below matter, and a
                // malformed sequence must not overflow.
                parameter = parameter *| 10 +| (byte[0] - '0');
                have_parameter = true;
            },
            ';' => {},
            'A' => return .up,
            'B' => return .down,
            'C' => return .right,
            'D' => return .left,
            'H' => return .home,
            'F' => return .end,
            '~' => {
                if (!have_parameter) return .unknown;
                return switch (parameter) {
                    1, 7 => .home,
                    4, 8 => .end,
                    5 => .page_up,
                    6 => .page_down,
                    else => .unknown,
                };
            },
            else => return .unknown,
        }
    }
}

const Terminal = struct {
    original: std.posix.termios,
    active: bool = false,

    /// Puts the terminal in raw mode and switches to the alternate screen.
    /// `original` is the state `leave` restores, captured once at startup.
    fn enter(io: Io, original: std.posix.termios) !Terminal {
        const fd = std.posix.STDIN_FILENO;
        var raw = original;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        try std.posix.tcsetattr(fd, .NOW, raw);
        errdefer std.posix.tcsetattr(fd, .NOW, original) catch {};
        Io.File.stdout().writeStreamingAll(io, enter_sequence) catch |err| {
            // A partial write may have hidden the cursor or entered the
            // alternate screen; undo that before reporting the failure.
            Io.File.stdout().writeStreamingAll(io, leave_sequence) catch {};
            return err;
        };
        return .{ .original = original, .active = true };
    }

    fn leave(self: *Terminal, io: Io) void {
        if (!self.active) return;
        // Best effort: restoring the terminal is cleanup, and a broken stdout
        // or tty must not stop the process from restoring what it can.
        Io.File.stdout().writeStreamingAll(io, leave_sequence) catch {};
        std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, self.original) catch {};
        self.active = false;
    }
};

test "truncateToWidth stops at a codepoint boundary" {
    try std.testing.expectEqualStrings("ab", truncateToWidth("abcdef", 2));
    try std.testing.expectEqualStrings("hé", truncateToWidth("héllo", 2));
    try std.testing.expectEqualStrings("h", truncateToWidth("héllo", 1));
}

test "displayWidth counts wide and combining characters" {
    try std.testing.expectEqual(@as(usize, 5), displayWidth("héllo"));
    try std.testing.expectEqual(@as(usize, 1), displayWidth("e\u{301}"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("日本"));
    try std.testing.expectEqualStrings("日本", truncateToWidth("日本語", 5));
}

test "actionOf maps movement keys" {
    try std.testing.expectEqual(Action.up, actionOf(.{ .char = 'k' }));
    try std.testing.expectEqual(Action.down, actionOf(.down));
    try std.testing.expectEqual(Action.quit, actionOf(.{ .char = 'q' }));
    try std.testing.expectEqual(Action.edit, actionOf(.enter));
    try std.testing.expectEqual(Action.expand, actionOf(.right));
    try std.testing.expectEqual(Action.collapse, actionOf(.{ .char = 'h' }));
}

test "compactDuplicates keeps one row per group" {
    const gpa = std.testing.allocator;
    const entries = [_]scan.Entry{
        fakeEntry("a/AGENTS.md", 0),
        fakeEntry("b/AGENTS.md", 0),
        fakeEntry("c/CLAUDE.md", 1),
    };
    var rows: std.ArrayList(tree.Row) = .empty;
    defer rows.deinit(gpa);
    try rows.appendSlice(gpa, &.{
        .{ .dir = .{ .node = 0, .depth = 0, .name = "a", .expanded = false } },
        .{ .file = .{ .entry = 0, .depth = 1 } },
        .{ .dir = .{ .node = 1, .depth = 0, .name = "b", .expanded = false } },
        .{ .file = .{ .entry = 1, .depth = 1 } },
        .{ .dir = .{ .node = 2, .depth = 0, .name = "c", .expanded = false } },
        .{ .file = .{ .entry = 2, .depth = 1 } },
    });

    try compactDuplicates(gpa, &rows, &entries, 2);

    try std.testing.expectEqual(@as(usize, 5), rows.items.len);
    try std.testing.expectEqual(@as(usize, 0), rows.items[1].file.entry);
    try std.testing.expectEqual(@as(usize, 2), rows.items[4].file.entry);
}

fn fakeEntry(rel_path: []const u8, group: usize) scan.Entry {
    return .{
        // The test never writes through `path`; it only satisfies the owned-slice field.
        .path = @constCast(rel_path),
        .rel_path = rel_path,
        .name = std.fs.path.basename(rel_path),
        .digest = std.mem.zeroes(scan.Digest),
        .group = group,
    };
}
