const std = @import("std");
const Io = std.Io;
const Self = @This();
pub const BLOCK_LEN = 1 << 14;

pub const MessageTag = enum(u8) {
    choke,
    unchoke,
    interested,
    not_interested,
    have,
    bitfield,
    request,
    piece,
    cancel,
};
pub const Message = union(MessageTag) {
    choke,
    unchoke,
    interested,
    not_interested,
    have,
    bitfield: []u8,
    request: Request,
    piece: struct { index: u32, begin: u32, block: []u8 },
    cancel,
};

pub const Request = struct { index: u32, begin: u32, length: u32 };

pub fn sendHandshake(writer: *Io.Writer, hash: [20]u8) !void {
    try writer.writeByte(19);
    try writer.print("BitTorrent protocol", .{});
    try writer.splatByteAll(0, 8);
    try writer.writeAll(&hash);
    try writer.print("01234567890123456789", .{});
    try writer.flush();
}

pub fn receiveHandshake(reader: *Io.Reader, info_hash: [20]u8) ![20]u8 {
    if (try reader.takeByte() != 19) return error.BadResponse;
    if (!std.mem.eql(u8, "BitTorrent protocol", try reader.take(19))) return error.BadResponse;
    try reader.discardAll(8);
    if (!std.mem.eql(u8, &info_hash, try reader.take(20))) return error.BadResponse;

    const peer_id = try reader.takeArray(20);
    return peer_id.*;
}

pub fn receiveMessage(reader: *Io.Reader, comptime tag: MessageTag) !@FieldType(Message, @tagName(tag)) {
    const msg = try receiveMessageEnum(reader, tag);
    return @field(msg, @tagName(tag));
}

pub fn receiveMessageEnum(reader: *Io.Reader, comptime tag: MessageTag) !Message {
    const len = l: switch (try reader.takeInt(u32, .big)) {
        0 => continue :l try reader.takeInt(u32, .big),
        else => |num| break :l num,
    };
    // std.debug.print("len: {d}\n", .{len});

    const received_tag = try reader.takeEnum(MessageTag, .big);
    if (received_tag != tag) {
        std.debug.print("Unexpected tag: {t}\n", .{received_tag});
        return error.UnexpectedMessage;
    }

    switch (received_tag) {
        .bitfield => return .{ .bitfield = try reader.take(len - 1) },
        .piece => {
            const index = try reader.takeInt(u32, .big);
            const begin = try reader.takeInt(u32, .big);
            const block = try reader.take(len - 9);
            return .{ .piece = .{ .index = index, .begin = begin, .block = block } };
        },
        .unchoke => return .unchoke,
        .choke => return .choke,
        .interested => return .interested,
        .not_interested => return .not_interested,
        .have => return .have,
        .cancel => return .cancel,
        .request => unreachable,
    }
}

pub fn sendMessage(writer: *Io.Writer, msg: Message) !void {
    switch (msg) {
        .request => |req| {
            try writer.writeInt(u32, 13, .big);
            try writer.writeByte(@backingInt(Message.request));
            try writer.writeInt(u32, req.index, .big);
            try writer.writeInt(u32, req.begin, .big);
            try writer.writeInt(u32, req.length, .big);
        },
        else => {
            try writer.writeInt(u32, 1, .big);
            try writer.writeByte(@backingInt(msg));
        },
    }
    try writer.flush();
}
