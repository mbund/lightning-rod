//! How packets are framed for the wire, and how small ones are packed into one: what is written
//! before the worker frames a packet, and what it reads.

const std = @import("std");
/// Bytes kept before a packet for its frame header.
pub const headroom = 6;

pub const Frame = struct {
    id: i32,
    payload: []const u8,
    body: []const u8,
    length: usize,
};

pub const max_frame_bytes: usize = (1 << 21) - 1;

pub fn frame(bytes: []const u8, max_packet: usize) error{ Incomplete, Malformed }!Frame {
    const length, const rest = try readVarint(bytes);
    if (length < 0 or length > @min(max_packet, max_frame_bytes) or bytes.len - rest.len > 3) return error.Malformed;

    const n: usize = @intCast(length);
    if (rest.len < n) return error.Incomplete;
    const id, const payload = try readVarint(rest[0..n]);
    return .{ .id = id, .payload = payload, .body = rest[0..n], .length = bytes.len - rest.len + n };
}

pub fn readVarint(bytes: []const u8) error{ Incomplete, Malformed }!struct { i32, []const u8 } {
    var value: u32 = 0;

    for (0..5) |i| {
        if (i >= bytes.len) return error.Incomplete;

        const b = bytes[i];
        if (i == 4 and b > 15) return error.Malformed;
        value |= @as(u32, b & 0x7f) << @intCast(i * 7);
        if (b & 0x80 == 0) return .{ @bitCast(value), bytes[i + 1 ..] };
    }

    return error.Malformed;
}

/// Where a piece's length goes in the header before it.
pub fn writePieceLength(header: []u8, length: usize) void {
    std.mem.writeInt(u16, header[0..2], @intCast(length), .little);
}

pub fn readPieceLength(header: []const u8) usize {
    return std.mem.readInt(u16, header[0..2], .little);
}

/// The packets a packet published carries, in the order they go out: itself, or each piece packed
/// into it, unframed, as whoever reads what was published before the worker frames it sees them.
pub const Pieces = struct {
    bytes: []const u8,
    left: usize,
    packed_pieces: bool,

    /// Of a packet's bytes and how many pieces were packed into it, none for a packet as it is.
    pub fn ofBytes(bytes: []const u8, pieces: u16) Pieces {
        return .{ .bytes = bytes, .left = if (pieces == 0) 1 else pieces, .packed_pieces = pieces != 0 };
    }

    pub fn next(self: *Pieces) ?[]const u8 {
        if (self.left == 0) return null;
        self.left -= 1;
        if (!self.packed_pieces) return self.bytes;
        const length = readPieceLength(self.bytes);
        const piece = self.bytes[headroom..][0..length];
        self.bytes = self.bytes[headroom + length ..];
        return piece;
    }
};

/// Packed pieces as they go on the wire: each framed on its own by `framePiece` in the header
/// before it, below `threshold` so none compresses, and moved down against the last, so the
/// frames follow one another from the start of `payload`. `framePiece` is handed a piece's header
/// and bytes, as a packet's storage holds its headroom and bytes, and frames it in place. No
/// frame outgrows its header, so each moves down onto bytes already framed or its own.
pub fn framePieces(payload: []u8, pieces: usize, threshold: ?usize, context: anytype, comptime framePiece: fn (@TypeOf(context), []u8, usize) anyerror![]const u8) ![]const u8 {
    var read: usize = 0;
    var written: usize = 0;
    var count: usize = 0;
    while (read < payload.len) : (count += 1) {
        if (payload.len - read < headroom) return error.InvalidPieces;
        const length = readPieceLength(payload[read..]);
        if (length == 0 or length > payload.len - read - headroom) return error.InvalidPieces;
        if (threshold) |limit| if (length >= limit) return error.InvalidPieces;
        const piece = payload[read..][0 .. headroom + length];
        const framed = try framePiece(context, piece, length);
        const start = @intFromPtr(framed.ptr);
        if (start < @intFromPtr(piece.ptr) or start + framed.len > @intFromPtr(piece.ptr) + piece.len) return error.FrameTooLarge;
        std.mem.copyForwards(u8, payload[written..][0..framed.len], framed);
        written += framed.len;
        read += piece.len;
    }
    if (count != pieces) return error.InvalidPieces;
    return payload[0..written];
}
