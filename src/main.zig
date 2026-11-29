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
        for (torrent.pieces()) |piece| {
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
        _ = argsIter.next();
        const torrentFile = argsIter.next() orelse return error.InvalidArgLength;
        _ = argsIter.next();
        var r_buffer: [1024]u8 = undefined;
        var w_buffer: [1024]u8 = undefined;
        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrentFile, gpa, .unlimited);
        defer gpa.free(bencode);

        const torrent = try BitTorrent.fromBencode(gpa, bencode);
        const tracker_resp = try torrent.getPeers(gpa, io);
        defer tracker_resp.deinit(gpa);
        const connection = try tracker_resp.peers[0].connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer connection.close(io);
        var reader = connection.reader(io, &r_buffer);
        var writer = connection.writer(io, &w_buffer);
        try downloadPiece(&reader.interface, &writer.interface, &torrent);
    } else {
        return error.InvalidCommand;
    }
}

fn download(connection: *std.http.Client.Connection, torrent: *const BitTorrent) Io.Cancelable!void {
    downloadPiece(connection, torrent) catch |err| {
        std.debug.print("Error downloading: {}\n", .{err});
        return error.Canceled;
    };
}

fn downloadPiece(reader: *Io.Reader, writer: *Io.Writer, torrent: *const BitTorrent) !void {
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
    try Peer.sendMessage(writer, .{ .request = .{ .begin = 0, .index = 0, .length = Peer.piece_len } });
    std.debug.print("Sent request\n", .{});
    const piece = try Peer.receiveMessage(reader, .piece);
    std.debug.print("Received piece: {any}\n", .{piece});
}
