const Self = @This();

const std = @import("std");
const BitTorrent = @import("Torrent.zig").BitTorrent;
const Peer = @import("Peer.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

connections: []Io.net.Stream,
torrent: *const BitTorrent,
len: usize = 0,

pub fn deinit(self: *Self, gpa: Allocator, io: Io) void {
    for (self.connections) |connection| connection.close(io);
    gpa.free(self.connections);
    self.len = 0;
}

pub fn init(gpa: std.mem.Allocator, io: Io, peers: []Io.net.IpAddress, torrent: *const BitTorrent) !Self {
    var connections = try gpa.alloc(Io.net.Stream, peers.len);
    var i: usize = 0;

    for (peers) |address| {
        connections[i] = address.connect(io, .{ .mode = .stream, .protocol = .tcp }) catch continue;
        i += 1;
    }

    if (i == 0) return error.NoPeers;

    return Self{ .connections = connections, .torrent = torrent, .len = i };
}

pub fn setupPeers(self: *Self, io: Io) !void {
    var group = Io.Group.init;
    for (self.connections) |*peer| group.async(io, setupPeer, .{ self, io, peer });
    try group.await(io);
}

fn setupPeer(self: *Self, io: Io, stream: *Io.net.Stream) Io.Cancelable!void {
    var r_buffer: [1 << 14]u8 = undefined;
    var w_buffer: [1 << 14]u8 = undefined;
    var connection_reader = stream.reader(io, &r_buffer);
    var connection_writer = stream.writer(io, &w_buffer);

    const run = struct {
        pub fn _(torrent: *const BitTorrent, reader: *Io.Reader, writer: *Io.Writer) !void {
            const info_hash = try torrent.infoHash();
            try Peer.sendHandshake(writer, info_hash);
            const peer_id = try Peer.receiveHandshake(reader, info_hash);
            std.debug.print("Peer ID: {x}\n", .{peer_id});
            const bitfield = Peer.receiveMessage(reader, .bitfield);
            std.debug.print("Bitfield: {any}\n", .{bitfield});
            try Peer.sendMessage(writer, .interested);
            std.debug.print("Sent interested\n", .{});
            try Peer.receiveMessage(reader, .unchoke);
            std.debug.print("Received unchoke\n", .{});
        }
    }._;

    run(self.torrent, &connection_reader.interface, &connection_writer.interface) catch |err| {
        std.debug.print("Error setting up peer: {}\n", .{err});
        return error.Canceled;
    };
}

pub fn downloadPiece(self: *Self, gpa: Allocator, io: Io, file_writer: *Io.Writer, piece_index: u32) !void {
    const piece_len, const requests = try self.torrent.pieceChunks(gpa, piece_index);
    defer gpa.free(requests);

    var requests_buffer: []Peer.Request = try gpa.alloc(Peer.Request, requests.len);
    defer gpa.free(requests_buffer);
    var queue = Io.Queue(Peer.Request).init(requests_buffer[0..]);
    defer queue.close(io);
    try queue.putAll(io, requests);

    var piece = try gpa.alloc(u8, piece_len);
    defer gpa.free(piece);
    var downloadGroup = Io.Group.init;
    for (self.connections) |*connection| downloadGroup.async(io, downloadChunks, .{ io, connection, &queue, &piece });
    try downloadGroup.await(io);

    std.debug.print("Received piece\n", .{});
    var piece_hash: [20]u8 = undefined;
    var hash_buffer: [1 << 14]u8 = undefined;
    var hash_writer = Io.Writer.Hashing(std.crypto.hash.Sha1).init(&hash_buffer);
    try hash_writer.writer.writeAll(piece);
    hash_writer.hasher.final(&piece_hash);
    std.debug.assert(std.mem.eql(u8, &piece_hash, &self.torrent.pieceHashes()[piece_index]));
    try file_writer.writeAll(piece);
}

fn downloadChunks(io: Io, stream: *Io.net.Stream, queue: *Io.Queue(Peer.Request), final_buffer: *[]u8) Io.Cancelable!void {
    var r_buffer: [1 << 14]u8 = undefined;
    var w_buffer: [1 << 14]u8 = undefined;
    var connection_reader = stream.reader(io, &r_buffer);
    var connection_writer = stream.writer(io, &w_buffer);

    const run = struct {
        pub fn _(_io: Io, q: *Io.Queue(Peer.Request), f_buffer: *[]u8, reader: *Io.Reader, writer: *Io.Writer) !void {
            var requests_buffer: [5]Peer.Request = undefined;
            while (q.get(_io, requests_buffer[0..], 0)) |i| {
                if (i == 0) break;

                for (requests_buffer[0..i]) |req| {
                    Peer.sendMessage(writer, .{ .request = req }) catch |err| {
                        std.debug.print("Error sending chunk request: {}\n", .{err});
                        try q.putOne(_io, req);
                        continue;
                    };
                    const msg = Peer.receiveMessage(reader, .piece) catch |err| {
                        std.debug.print("Error receiving chunk: {}\n", .{err});
                        try q.putOne(_io, req);
                        continue;
                    };
                    @memcpy(f_buffer.*[msg.begin..][0..req.length], msg.block);
                    std.debug.print("Downloaded chunk\n", .{});
                }
            } else |err| {
                std.debug.print("Error downloading chunk: {}\n", .{err});
                return err;
            }
        }
    }._;

    run(io, queue, final_buffer, &connection_reader.interface, &connection_writer.interface) catch |err| {
        std.debug.print("Error downloading chunk: {}\n", .{err});
        return error.Canceled;
    };
}
