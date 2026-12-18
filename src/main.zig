//! skillseek: finds agent instruction and skill files and edits identical
//! copies together.

const std = @import("std");
const cli = @import("cli.zig");
const scan = @import("scan.zig");
const tui = @import("tui.zig");

const usage =
    \\Usage: skillseek [root]
    \\       skillseek <command> [options] [roots...]
    \\
    \\Scans root (default: .) for AGENTS.md, CLAUDE.md and skills/*/SKILL.md files,
    \\then opens a terminal picker for editing identical copies together.
    \\
    \\Commands:
    \\  list [--json] [roots...]       List matching files, one path per line
    \\  groups [--json] [roots...]     List identical-copy groups
    \\  status [roots...]              Report names with differing copies; exit 2 on drift
    \\  sync <path> [--dry-run] [roots...]
    \\                                 Propagate one file to its identical copies
    \\
    \\Roots default to .; a directory named like a command needs ./name.
    \\
    \\Keys: j/k or arrows move, enter opens a file or folds a directory,
    \\h/l fold, g/G jump, r rescans, q quits.
    \\Editor: $VISUAL, then $EDITOR.
    \\
;

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| switch (err) {
        error.NotATerminal => std.process.fatal(
            "skillseek needs a terminal on stdin and stdout",
            .{},
        ),
        error.EditorNotSet => std.process.fatal(
            "set $EDITOR or $VISUAL to the editor to use",
            .{},
        ),
        else => {
            std.debug.print("skillseek: {t}\n", .{err});
            std.process.exit(1);
        },
    };
}

test {
    _ = @import("cli.zig");
    _ = @import("files.zig");
    _ = @import("scan.zig");
    _ = @import("tree.zig");
    _ = @import("editor.zig");
    _ = @import("tui.zig");
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 2) {
        if (cli.commandFor(args[1])) |command| {
            const code = try cli.run(init.gpa, init.io, command, args[2..]);
            if (code != 0) std.process.exit(code);
            return;
        }
    }
    if (args.len > 2) {
        std.debug.print("{s}", .{usage});
        return error.TooManyArguments;
    }
    const root = if (args.len == 2) args[1] else ".";
    if (std.mem.eql(u8, root, "-h") or std.mem.eql(u8, root, "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }

    var collection = try scan.scan(init.gpa, init.io, root);
    defer collection.deinit(init.gpa);
    try tui.run(init.gpa, init.io, &collection, init.environ_map);
}
