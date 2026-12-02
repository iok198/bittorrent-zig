const std = @import("std");
const Io = std.Io;

const Parser = @import("parser.zig");
const Tokenizer = @import("Tokenizer.zig");
const Bencode = @import("bencode.zig");
const BitTorrent = @import("Torrent.zig").BitTorrent;
const Peer = @import("Peer.zig");
const Downloader = @import("Downloader.zig");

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
        const torrentFile = argsIter.next() orelse return error.InvalidArgLength;
        const url = argsIter.next() orelse return error.InvalidArgLength;

        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrentFile, gpa, .unlimited);
        defer gpa.free(bencode);
        const torrent = try BitTorrent.fromBencode(gpa, bencode);
        const address = try Io.net.IpAddress.parseLiteral(url);

        var connection = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer connection.close(io);
        var r_buffer: [1024]u8 = undefined;
        var w_buffer: [1024]u8 = undefined;
        var reader = connection.reader(io, r_buffer[0..]);
        var writer = connection.writer(io, w_buffer[0..]);

        const info_hash = try torrent.infoHash();
        try Peer.sendHandshake(&writer.interface, info_hash);
        const peer_id = try Peer.receiveHandshake(&reader.interface, info_hash);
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
        var downloader = try Downloader.init(gpa, io, tracker_resp.peers, &torrent);
        defer downloader.deinit(gpa, io);
        try downloader.setupPeers(io);
        const file = try std.Io.Dir.cwd().createFile(io, piece_file, .{});
        defer file.close(io);
        var buffer: [1 << 14]u8 = undefined;
        var file_writer = file.writer(io, &buffer);
        try downloader.downloadPiece(gpa, io, &file_writer.interface, piece_index);
    } else if (eql(u8, "download", command)) {
        _ = argsIter.next();
        const piece_file = argsIter.next() orelse return error.InvalidArgLength;
        const torrent_file = argsIter.next() orelse return error.InvalidArgLength;
        const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrent_file, gpa, .unlimited);
        defer gpa.free(bencode);

        const torrent = try BitTorrent.fromBencode(gpa, bencode);
        const tracker_resp = try torrent.getPeers(gpa, io);
        defer tracker_resp.deinit(gpa);
        var downloader = try Downloader.init(gpa, io, tracker_resp.peers, &torrent);
        defer downloader.deinit(gpa, io);
        try downloader.setupPeers(io);
        const file = try std.Io.Dir.cwd().createFile(io, piece_file, .{});
        defer file.close(io);
        var buffer: [1 << 14]u8 = undefined;
        var file_writer = file.writer(io, &buffer);

        for (0..torrent.pieceHashes().len) |piece_index| {
            try downloader.downloadPiece(gpa, io, &file_writer.interface, @intCast(piece_index));
            std.debug.print("Downloaded piece: {d}\n", .{piece_index});
            std.debug.print("---\n", .{});
        }
    } else {
        return error.InvalidCommand;
    }
}
