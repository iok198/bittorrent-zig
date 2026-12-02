const std = @import("std");
const Io = std.Io;

const Parser = @import("parser.zig");
const Tokenizer = @import("Tokenizer.zig");
const Bencode = @import("bencode.zig");
const BitTorrent = @import("Torrent.zig").BitTorrent;
const Peer = @import("Peer.zig");
const Downloader = @import("Downloader.zig");
const Command = @import("cli.zig").Command;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var stdout = std.Io.File.stdout().writer(io, &.{});

    const command = try Command.parseArgs(&init.minimal.args);
    switch (command) {
        .decode => |input| {
            var tokenizer = Tokenizer.init(input);
            var parsed = try Parser.parse(gpa, &tokenizer);
            defer parsed.deinit(gpa);
            try parsed.write(&stdout.interface, gpa, true);
        },
        .info => |torrent_file| {
            const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrent_file, gpa, .unlimited);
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
        },
        .peers => |torrent_file| {
            const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrent_file, gpa, .unlimited);
            defer gpa.free(bencode);
            const torrent = try BitTorrent.fromBencode(gpa, bencode);
            const resp = try torrent.getPeers(gpa, io);
            defer resp.deinit(gpa);
            for (resp.peers) |peer| {
                try stdout.interface.print("{f}\n", .{peer});
            }
        },
        .bencode => |torrent_file| {
            const bencode = try std.Io.Dir.cwd().readFileAlloc(io, torrent_file, gpa, .unlimited);
            defer gpa.free(bencode);
            var tokenizer = Tokenizer.init(bencode);
            var parsed = try Parser.parse(gpa, &tokenizer);
            defer parsed.deinit(gpa);
            try parsed.write(&stdout.interface, gpa, true);
        },
        .handshake => |args| {
            const bencode = try std.Io.Dir.cwd().readFileAlloc(io, args.torrent_file, gpa, .unlimited);
            defer gpa.free(bencode);
            const torrent = try BitTorrent.fromBencode(gpa, bencode);
            const address = try Io.net.IpAddress.parseLiteral(args.url);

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
        },
        .download_piece => |args| {
            const bencode = try std.Io.Dir.cwd().readFileAlloc(io, args.torrent_file, gpa, .unlimited);
            defer gpa.free(bencode);

            const torrent = try BitTorrent.fromBencode(gpa, bencode);
            const tracker_resp = try torrent.getPeers(gpa, io);
            defer tracker_resp.deinit(gpa);
            var downloader = try Downloader.init(gpa, io, tracker_resp.peers, &torrent);
            defer downloader.deinit(gpa, io);
            try downloader.setupPeers(io);
            const file = try std.Io.Dir.cwd().createFile(io, args.piece_file, .{});
            defer file.close(io);
            var buffer: [1 << 14]u8 = undefined;
            var file_writer = file.writer(io, &buffer);
            try downloader.downloadPiece(gpa, io, &file_writer.interface, args.piece_index);
            std.debug.print("Downloaded piece\n", .{});
        },
        .download => |args| {
            const bencode = try std.Io.Dir.cwd().readFileAlloc(io, args.torrent_file, gpa, .unlimited);
            defer gpa.free(bencode);

            const torrent = try BitTorrent.fromBencode(gpa, bencode);
            const tracker_resp = try torrent.getPeers(gpa, io);
            defer tracker_resp.deinit(gpa);
            var downloader = try Downloader.init(gpa, io, tracker_resp.peers, &torrent);
            defer downloader.deinit(gpa, io);
            try downloader.setupPeers(io);
            const file = try std.Io.Dir.cwd().createFile(io, args.piece_file, .{});
            defer file.close(io);
            var buffer: [1 << 14]u8 = undefined;
            var file_writer = file.writer(io, &buffer);

            const pieces_len = torrent.pieceHashes().len;
            for (0..pieces_len) |piece_index| {
                try downloader.downloadPiece(gpa, io, &file_writer.interface, @intCast(piece_index));
                std.debug.print("Downloaded piece {d}/{d}\n", .{ piece_index + 1, pieces_len });
            }
            std.debug.print("Downloaded file\n", .{});
        },
    }
}
