//! Whole-file IO and content digests.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// A BLAKE3 digest of a file's contents.
pub const Digest = [32]u8;

/// Largest file the scanner or editor will touch.
pub const max_file_bytes = 64 * 1024 * 1024;

/// Returns the BLAKE3 digest of `bytes`.
pub fn digest(bytes: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.Blake3.hash(bytes, &out, .{});
    return out;
}

/// Reads the whole file at `absolute_path`.
///
/// Caller owns the returned memory and must free it with `gpa`.
/// Returns `error.StreamTooLong` if the file is at least `limit` bytes.
pub fn readAllAbsolute(gpa: Allocator, io: Io, absolute_path: []const u8, limit: Io.Limit) ![]u8 {
    const file = try Io.Dir.openFileAbsolute(io, absolute_path, .{});
    defer file.close(io);
    var file_reader = file.reader(io, &.{});
    return file_reader.interface.allocRemaining(gpa, limit) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        else => |e| return e,
    };
}

/// Returns the BLAKE3 digest of the file at `absolute_path`.
pub fn digestAbsolute(gpa: Allocator, io: Io, absolute_path: []const u8, limit: Io.Limit) !Digest {
    const content = try readAllAbsolute(gpa, io, absolute_path, limit);
    defer gpa.free(content);
    return digest(content);
}

/// Replaces the file at `absolute_path` with `content`, atomically.
///
/// The new contents are written to a temporary file in the same directory and
/// renamed over the destination, so a failure leaves the original intact.
pub fn writeAllAbsolute(io: Io, absolute_path: []const u8, content: []const u8) !void {
    const dir_path = std.fs.path.dirname(absolute_path) orelse return error.NotAbsolute;
    const name = std.fs.path.basename(absolute_path);
    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);
    // Keep the destination's mode; a fresh temp file would otherwise reset it
    // to 0o666 minus the umask.
    const permissions: Io.File.Permissions = permissions: {
        const stat = dir.statFile(io, name, .{}) catch break :permissions .default_file;
        break :permissions stat.permissions;
    };
    var atomic = try dir.createFileAtomic(io, name, .{
        .replace = true,
        .permissions = permissions,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, content);
    try atomic.replace(io);
}

test "digest distinguishes contents" {
    const a = digest("agents");
    const b = digest("agents\n");
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    try std.testing.expectEqual(a, digest("agents"));
}
