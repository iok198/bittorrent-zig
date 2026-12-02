const std = @import("std");
const Io = std.Io;

const Parser = @import("parser.zig");
const Tokenizer = @import("Tokenizer.zig");
const Bencode = @import("bencode.zig");
const BitTorrent = @import("Torrent.zig").BitTorrent;
const Peer = @import("Peer.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var argsIter = init.minimal.args.iterate();
    _ = argsIter.next();
    const command = argsIter.next() orelse return error.InvalidArgLength;
    const eql = std.mem.eql;

    var stdout = std.Io.File.stdout().writer(io, &.{});

    if (eql(u8, "decode", command)) {
        const input = argsIter.next() orelse return error.InvalidArgLength;
        var tokenizer = Tokenizer.init(input);
        var parsed = try Parser.parse(gpa, &tokenizer);
        defer parsed.deinit(gpa);
        try parsed.write(&stdout.interface, gpa, true);
    } else if (eql(u8, "info", command)) {
        const torrentFile = argsIter.next() orelse return error.InvalidArgLength;
        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrentFile, gpa, .unlimited);
        defer gpa.free(bencode);
        const torrent = try BitTorrent.fromBencode(gpa, bencode);
        try stdout.interface.print("Tracker URL: {s}\n", .{torrent.announce});
        try stdout.interface.print("Length: {d}\n", .{torrent.info.length});
        try stdout.interface.print("Info Hash: {x}\n", .{try torrent.infoHash()});
        try stdout.interface.print("Piece Length: {d}\n", .{torrent.info.@"piece length"});
        try stdout.interface.print("Piece Hashes:\n", .{});
        for (torrent.pieceHashes()) |piece| {
            try stdout.interface.print("{x}\n", .{piece});
        }
    } else if (eql(u8, "peers", command)) {
        const torrentFile = argsIter.next() orelse return error.InvalidArgLength;
        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrentFile, gpa, .unlimited);
        defer gpa.free(bencode);
        const torrent = try BitTorrent.fromBencode(gpa, bencode);
        const resp = try torrent.getPeers(gpa, io);
        defer resp.deinit(gpa);
        for (resp.peers) |peer| {
            try stdout.interface.print("{f}\n", .{peer});
        }
    } else if (eql(u8, "bencode", command)) {
        const torrentFile = argsIter.next() orelse return error.InvalidArgLength;
        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrentFile, gpa, .unlimited);
        defer gpa.free(bencode);
        var tokenizer = Tokenizer.init(bencode);
        var parsed = try Parser.parse(gpa, &tokenizer);
        defer parsed.deinit(gpa);
        try parsed.write(&stdout.interface, gpa, true);
    } else if (eql(u8, "handshake", command)) {
        var url_buffer: [Io.net.HostName.max_len]u8 = undefined;
        const torrentFile = argsIter.next() orelse return error.InvalidArgLength;
        const url = argsIter.next() orelse return error.InvalidArgLength;

        const formattedUrl = try gpa.print("http://{s}", .{url});
        defer gpa.free(formattedUrl);
        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrentFile, gpa, .unlimited);
        defer gpa.free(bencode);
        const torrent = try BitTorrent.fromBencode(gpa, bencode);
        const uri = try std.Uri.parse(formattedUrl);
        var client = std.http.Client{ .allocator = gpa, .io = io };

        var connection = try client.connectTcp(try .fromUri(uri, url_buffer[0..]), uri.port.?, .plain);
        defer connection.destroy(io);
        const reader = connection.reader();
        const writer = connection.writer();

        const info_hash = try torrent.infoHash();
        try Peer.sendHandshake(writer, info_hash);
        const peer_id = try Peer.receiveHandshake(reader, info_hash);
        try stdout.interface.print("Peer ID: {x}\n", .{peer_id});
    } else if (eql(u8, "download_piece", command)) {
        _ = argsIter.next();
        const piece_file = argsIter.next() orelse return error.InvalidArgLength;
        const torrent_file = argsIter.next() orelse return error.InvalidArgLength;
        const piece_index = try std.fmt.parseInt(u32, argsIter.next() orelse return error.InvalidArgLength, 10);
        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrent_file, gpa, .unlimited);
        defer gpa.free(bencode);

        const torrent = try BitTorrent.fromBencode(gpa, bencode);
        const tracker_resp = try torrent.getPeers(gpa, io);
        defer tracker_resp.deinit(gpa);
        const connections = c: {
            var connections = try gpa.alloc(Io.net.Stream, tracker_resp.peers.len);
            for (tracker_resp.peers, 0..) |address, i| {
                connections[i] = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
            }
            break :c connections;
        };
        defer {
            for (connections) |connection| connection.close(io);
            gpa.free(connections);
        }
        var connectGroup = Io.Group.init;
        for (connections) |*connection| connectGroup.async(io, runGroup, .{ io, connection, &torrent });
        try connectGroup.await(io);
        std.debug.print("---\n", .{});

        const piece_len, const requests = try torrent.pieceChunks(gpa, piece_index);
        defer gpa.free(requests);
        var requests_buffer: []Peer.Request = try gpa.alloc(Peer.Request, requests.len);
        defer gpa.free(requests_buffer);
        var queue = Io.Queue(Peer.Request).init(requests_buffer[0..]);
        defer queue.close(io);
        try queue.putAll(io, requests);

        var piece = try gpa.alloc(u8, piece_len);
        defer gpa.free(piece);
        var downloadGroup = Io.Group.init;
        for (connections) |*connection| downloadGroup.async(io, runDownloads, .{ io, connection, &queue, &piece });
        try downloadGroup.await(io);

        std.debug.print("Received piece\n", .{});
        var piece_hash: [20]u8 = undefined;
        var hash_buffer: [1 << 14]u8 = undefined;
        var hash_writer = Io.Writer.Hashing(std.crypto.hash.Sha1).init(&hash_buffer);
        try hash_writer.writer.writeAll(piece);
        hash_writer.hasher.final(&piece_hash);
        std.debug.assert(eql(u8, &piece_hash, &torrent.pieceHashes()[piece_index]));
        const file = try std.Io.Dir.cwd().createFile(io, piece_file, .{});
        defer file.close(io);
        var file_writer = file.writer(io, &hash_buffer);
        try file_writer.interface.writeAll(piece);
        try file_writer.interface.flush();
    } else {
        return error.InvalidCommand;
    }
}

fn runGroup(io: Io, stream: *Io.net.Stream, torrent: *const BitTorrent) Io.Cancelable!void {
    setUpPeer(io, stream, torrent) catch |err| {
        std.debug.print("Error: {}\n", .{err});
        return error.Canceled;
    };
}

fn setUpPeer(io: Io, stream: *Io.net.Stream, torrent: *const BitTorrent) !void {
    var r_buffer: [1 << 14]u8 = undefined;
    var w_buffer: [1 << 14]u8 = undefined;
    var connection_reader = stream.reader(io, &r_buffer);
    const reader = &connection_reader.interface;
    var connection_writer = stream.writer(io, &w_buffer);
    const writer = &connection_writer.interface;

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

const Iterator = struct {
    items: []Peer.Request,
    index: usize,
    mutex: Io.Mutex,

    fn next(self: *@This(), io: Io) !?Peer.Request {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        defer self.index += 1;
        return if (self.index < self.items.len) self.items[self.index] else null;
    }
};

fn runDownloads(io: Io, stream: *Io.net.Stream, queue: *Io.Queue(Peer.Request), final_buffer: *[]u8) Io.Cancelable!void {
    downloadChunks(io, stream, queue, final_buffer) catch |err| {
        std.debug.print("Error: {}\n", .{err});
        return error.Canceled;
    };
}

fn downloadChunks(io: Io, stream: *Io.net.Stream, queue: *Io.Queue(Peer.Request), final_buffer: *[]u8) !void {
    var r_buffer: [1 << 14]u8 = undefined;
    var w_buffer: [1 << 14]u8 = undefined;
    var connection_reader = stream.reader(io, &r_buffer);
    const reader = &connection_reader.interface;
    var connection_writer = stream.writer(io, &w_buffer);
    const writer = &connection_writer.interface;
    var requests_buffer: [5]Peer.Request = undefined;

    while (queue.get(io, requests_buffer[0..], 0)) |i| {
        if (i == 0) break;

        for (requests_buffer[0..i]) |req| {
            Peer.sendMessage(writer, .{ .request = req }) catch |err| {
                std.debug.print("Error sending chunk request: {}\n", .{err});
                try queue.putOne(io, req);
                continue;
            };
            const msg = Peer.receiveMessage(reader, .piece) catch |err| {
                std.debug.print("Error receiving chunk: {}\n", .{err});
                try queue.putOne(io, req);
                continue;
            };
            @memcpy(final_buffer.*[msg.begin..][0..req.length], msg.block);
            std.debug.print("Downloaded chunk\n", .{});
        }
    } else |err| {
        std.debug.print("Error downloading chunk: {}\n", .{err});
        return err;
    }
}
