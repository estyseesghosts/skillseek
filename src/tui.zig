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

const Style = enum { plain, bold, dim, inverse };

const Action = enum { none, quit, up, down, page_up, page_down, home, end, edit, rescan };

const Key = union(enum) {
    char: u8,
    up,
    down,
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

    var rows = try tree.build(gpa, collection.entries.items);
    defer rows.deinit(gpa);
    var file_rows: std.ArrayList(usize) = .empty;
    defer file_rows.deinit(gpa);
    try collectFileRows(gpa, rows.items, &file_rows);

    var selected: ?usize = if (file_rows.items.len > 0) 0 else null;
    var view: View = .{};
    var status: std.ArrayList(u8) = .empty;
    defer status.deinit(gpa);

    var terminal = try Terminal.enter(io);
    defer terminal.leave(io);

    while (true) {
        const selected_row: ?usize = if (selected) |ordinal| file_rows.items[ordinal] else null;
        try render(io, collection, rows.items, selected_row, &view, status.items);

        const action = actionOf(try readKey());
        switch (action) {
            .none => {},
            .quit => return,
            .up => {
                if (selected) |ordinal| selected = ordinal -| 1;
            },
            .down => {
                if (selected) |ordinal| selected = @min(ordinal + 1, file_rows.items.len - 1);
            },
            .page_up => {
                if (selected) |ordinal| selected = ordinal -| view.height;
            },
            .page_down => {
                // A non-null selection means there is at least one file row.
                if (selected) |ordinal| selected = @min(ordinal + view.height, file_rows.items.len - 1);
            },
            .home => {
                if (file_rows.items.len > 0) selected = 0;
            },
            .end => {
                if (file_rows.items.len > 0) selected = file_rows.items.len - 1;
            },
            .edit => {
                const ordinal = selected orelse continue;
                const entry_index = rows.items[file_rows.items[ordinal]].file.entry;
                terminal.leave(io);
                const result = editor_mod.editEntry(
                    gpa,
                    io,
                    collection,
                    entry_index,
                    editor_command.argv,
                );
                terminal = try Terminal.enter(io);
                if (result) |outcome| {
                    try reportEdit(gpa, &status, outcome);
                } else |err| {
                    try setStatus(gpa, &status, "edit failed: {t}", .{err});
                }
            },
            .rescan => {
                const fresh = scan.scan(gpa, io, collection.root) catch |err| {
                    try setStatus(gpa, &status, "rescan failed: {t}", .{err});
                    continue;
                };
                const fresh_rows = tree.build(gpa, fresh.entries.items) catch |err| {
                    var failed = fresh;
                    failed.deinit(gpa);
                    try setStatus(gpa, &status, "rescan failed: {t}", .{err});
                    continue;
                };
                collection.deinit(gpa);
                collection.* = fresh;
                rows.deinit(gpa);
                rows = fresh_rows;
                file_rows.clearRetainingCapacity();
                try collectFileRows(gpa, rows.items, &file_rows);
                selected = if (file_rows.items.len > 0) 0 else null;
                view = .{};
                try setStatus(gpa, &status, "rescanned: {d} files", .{collection.entries.items.len});
            },
        }
    }
}

fn reportEdit(gpa: Allocator, status: *std.ArrayList(u8), outcome: editor_mod.Outcome) !void {
    if (!outcome.editor_ok) {
        try setStatus(gpa, status, "editor exited with an error; edit not propagated", .{});
    } else if (!outcome.changed) {
        try setStatus(gpa, status, "no changes", .{});
    } else if (outcome.synced == 0 and outcome.failed == 0) {
        try setStatus(gpa, status, "edited; no identical copies to update", .{});
    } else if (outcome.failed == 0) {
        try setStatus(gpa, status, "edited; updated {d} identical copies", .{outcome.synced});
    } else {
        try setStatus(
            gpa,
            status,
            "edited; updated {d} copies, {d} failed",
            .{ outcome.synced, outcome.failed },
        );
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

fn collectFileRows(gpa: Allocator, rows: []const tree.Row, file_rows: *std.ArrayList(usize)) !void {
    for (rows, 0..) |row, index| {
        if (tree.entryIndex(row) != null) try file_rows.append(gpa, index);
    }
}

fn actionOf(key: Key) Action {
    return switch (key) {
        .char => |c| switch (c) {
            'q', 3 => .quit,
            'j' => .down,
            'k' => .up,
            'g' => .home,
            'G' => .end,
            'r' => .rescan,
            '\r', '\n' => .edit,
            else => .none,
        },
        .up => .up,
        .down => .down,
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
    var first = true;

    var line_buffer: [4096]u8 = undefined;

    const header = try std.fmt.bufPrint(
        &line_buffer,
        "skillseek  {s}",
        .{truncateToWidth(collection.root, width)},
    );
    try writeLine(writer, &first, header, width, .bold);
    const summary = try std.fmt.bufPrint(
        &line_buffer,
        "{d} files  {d} groups  {d} skipped",
        .{
            collection.entries.items.len,
            collection.groups.items.len,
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
        switch (row) {
            .dir => |dir| {
                var indent_buffer: [512]u8 = undefined;
                const indent = indentSpaces(&indent_buffer, dir.depth);
                const text = try std.fmt.bufPrint(
                    &line_buffer,
                    "{s}{s}/",
                    .{ indent, truncateToWidth(dir.name, width) },
                );
                try writeLine(writer, &first, text, width, .bold);
            },
            .file => |file| {
                const entry = collection.entries.items[file.entry];
                const group = collection.groups.items[entry.group];
                const hex = std.fmt.bytesToHex(entry.digest, .lower);
                var indent_buffer: [512]u8 = undefined;
                const indent = indentSpaces(&indent_buffer, file.depth);
                const name = truncateToWidth(entry.name, width);
                const text = if (group.count > 1)
                    try std.fmt.bufPrint(
                        &line_buffer,
                        "{s}{s}  {s}  x{d}",
                        .{ indent, name, hex[0..8], group.count },
                    )
                else
                    try std.fmt.bufPrint(
                        &line_buffer,
                        "{s}{s}  {s}",
                        .{ indent, name, hex[0..8] },
                    );
                const style: Style = if (selected_row == row_index) .inverse else .plain;
                try writeLine(writer, &first, text, width, style);
            },
        }
        drawn += 1;
    }
    while (drawn < tree_height) : (drawn += 1) {
        try writeLine(writer, &first, "", width, .plain);
    }

    if (status.len > 0) {
        try writeLine(writer, &first, status, width, .plain);
    } else {
        try writeLine(writer, &first, "", width, .plain);
    }
    try writeLine(writer, &first, "j/k move  enter edit  r rescan  q quit", width, .dim);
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
        .inverse => try writer.writeAll("\x1b[7m"),
    }
    try writer.writeAll(shown);
    if (style == .inverse) {
        var pad = width - displayWidth(shown);
        while (pad > 0) : (pad -= 1) try writer.writeByte(' ');
    }
    if (style != .plain) try writer.writeAll("\x1b[0m");
    try writer.writeAll("\x1b[K");
}

fn displayWidth(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        count += 1;
    }
    return count;
}

fn truncateToWidth(text: []const u8, width: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len and count < width) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) break;
        i += len;
        count += 1;
    }
    return text[0..i];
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
                parameter = parameter * 10 + (byte[0] - '0');
                have_parameter = true;
            },
            ';' => {},
            'A' => return .up,
            'B' => return .down,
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

    fn enter(io: Io) !Terminal {
        const fd = std.posix.STDIN_FILENO;
        const original = try std.posix.tcgetattr(fd);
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
        try Io.File.stdout().writeStreamingAll(io, enter_sequence);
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

test "actionOf maps movement keys" {
    try std.testing.expectEqual(Action.up, actionOf(.{ .char = 'k' }));
    try std.testing.expectEqual(Action.down, actionOf(.down));
    try std.testing.expectEqual(Action.quit, actionOf(.{ .char = 'q' }));
    try std.testing.expectEqual(Action.edit, actionOf(.enter));
}
