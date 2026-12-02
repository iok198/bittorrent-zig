const std = @import("std");
const Bencode = @import("bencode.zig");
const Peer = @import("Peer.zig");
const IpAddress = std.Io.net.IpAddress;

pub const BitTorrent = struct {
    const Self = @This();

    announce: []const u8,
    info: BitInfo,

    pub fn fromBencode(allocator: std.mem.Allocator, bencode: []const u8) !Self {
        const torrent = try Bencode.decode(allocator, BitTorrent, bencode);

        if (torrent.info.pieces.len % 20 != 0) return error.invalidPieces;
        return torrent;
    }

    pub fn pieceHashes(self: *const Self) []const [20]u8 {
        const hashes: []const [20]u8 = @ptrCast(self.info.pieces);
        return hashes;
    }

    pub fn infoHash(self: *const Self) ![20]u8 {
        var buffer: [1024]u8 = undefined;
        var writer: std.Io.Writer.Hashing(std.crypto.hash.Sha1) = .init(buffer[0..]);
        try Bencode.encode(&writer.writer, self.info);
        try writer.writer.flush();
        var hash_buffer: [20]u8 = undefined;
        writer.hasher.final(&hash_buffer);
        return hash_buffer;
    }

    pub fn getPeers(self: *const Self, allocator: std.mem.Allocator, io: std.Io) !TrackerResponse {
        var client = std.http.Client{ .allocator = allocator, .io = io };
        defer client.deinit();
        var bodyWriter = std.Io.Writer.Allocating.init(allocator);
        defer bodyWriter.deinit();

        const hash = try self.infoHash();
        var hash_writer = std.Io.Writer.Allocating.init(allocator);
        defer hash_writer.deinit();
        try std.Uri.Component.percentEncode(&hash_writer.writer, &hash, isUnreserved);
        const peer_id: [20]u8 = "iok198______________".*;
        const url = try allocator.print(
            \\{s}?peer_id={s}&left={d}&port=6881&downloaded=0&uploaded=0&compact=1&info_hash={s}
        , .{ self.announce, peer_id, self.info.length, hash_writer.written() });
        defer allocator.free(url);

        _ = try client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .response_writer = &bodyWriter.writer,
        });

        const resp = try Bencode.decode(allocator, struct { peers: []const u8, interval: u32 }, bodyWriter.written());
        if (resp.peers.len % 6 != 0) return error.BadPeersLength;

        const peers: []const [6]u8 = @ptrCast(resp.peers);
        var peers_list: []IpAddress = try allocator.alloc(IpAddress, peers.len);

        for (peers, 0..) |peer, i| {
            const port = std.mem.readInt(u16, &[2]u8{ peer[4], peer[5] }, .big);
            const bytes: [4]u8 = @constCast(peer[0..4]).*;
            const address = IpAddress{ .ip4 = .{ .bytes = bytes, .port = port } };
            peers_list[i] = address;
        }

        return .{ .peers = peers_list, .interval = resp.interval };
    }

    pub fn pieceChunks(self: *const Self, gpa: std.mem.Allocator, piece_index: u32) !struct { u32, []Peer.Request } {
        const piece_len = @min(self.info.@"piece length", self.info.length - (piece_index * self.info.@"piece length"));
        const block_len = (piece_len / Peer.BLOCK_LEN) + @as(u32, if (piece_len % Peer.BLOCK_LEN == 0) 0 else 1);
        var blocks = try gpa.alloc(Peer.Request, block_len);

        for (0..blocks.len) |i| {
            const index: u32 = @intCast(i);
            const len = @min(Peer.BLOCK_LEN, piece_len - (i * Peer.BLOCK_LEN));
            blocks[i] = .{ .begin = index * Peer.BLOCK_LEN, .index = piece_index, .length = len };
        }

        return .{ piece_len, blocks };
    }
};
pub const BitInfo = struct { length: u32, name: []const u8, @"piece length": u32, pieces: []const u8 };
pub const TrackerResponse = struct {
    peers: []IpAddress,
    interval: u32,

    pub fn deinit(self: *const @This(), gpa: std.mem.Allocator) void {
        gpa.free(self.peers);
    }
};

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '&' or c == '=' or c == '/' or c == ':' or c == '?';
}
