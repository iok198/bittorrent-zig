const std = @import("std");

pub const Command = union(enum) {
    decode: []const u8,
    info: []const u8,
    peers: []const u8,
    bencode: []const u8,
    handshake: struct { torrent_file: []const u8, url: []const u8 },
    download_piece: struct { piece_file: []const u8, torrent_file: []const u8, piece_index: u32 },
    download: struct { piece_file: []const u8, torrent_file: []const u8 },

    pub fn parseArgs(args: *const std.process.Args) !Command {
        var iter = args.iterate();
        _ = iter.next();
        const command = try iterNext(&iter);
        const eql = std.mem.eql;

        if (eql(u8, "decode", command)) {
            return .{ .decode = try iterNext(&iter) };
        } else if (eql(u8, "info", command)) {
            return .{ .info = try iterNext(&iter) };
        } else if (eql(u8, "peers", command)) {
            return .{ .peers = try iterNext(&iter) };
        } else if (eql(u8, "bencode", command)) {
            return .{ .bencode = try iterNext(&iter) };
        } else if (eql(u8, "handshake", command)) {
            return .{ .handshake = .{ .torrent_file = try iterNext(&iter), .url = try iterNext(&iter) } };
        } else if (eql(u8, "download_piece", command)) {
            _ = try iterNext(&iter);
            return .{ .download_piece = .{
                .piece_file = try iterNext(&iter),
                .torrent_file = try iterNext(&iter),
                .piece_index = try std.fmt.parseInt(u32, try iterNext(&iter), 10),
            } };
        } else if (eql(u8, "download", command)) {
            _ = try iterNext(&iter);
            return .{ .download = .{ .piece_file = try iterNext(&iter), .torrent_file = try iterNext(&iter) } };
        } else {
            return error.InvalidCommand;
        }
    }

    fn iterNext(iter: *std.process.Args.Iterator) ![]const u8 {
        return iter.next() orelse return error.InvalidArgLength;
    }
};
