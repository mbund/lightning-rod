//! The deflate model: fragments baked from drawn inputs, joined into streams among literals, and
//! whole buffers coded at once, against the plain bytes they stand for, read back by libdeflate and
//! by std's inflater. Streams are given little room at times, so they run out.
const std = @import("std");
const deflate = @import("deflate");
const fragments = deflate.fragments;
const model = @import("system").model;

const pieces_max = 6;
const output_max = 340_000;
const plain_max = 200_000;
const literal_max = 70_000;

/// Inflates with std, an implementation independent of the libdeflate decoder.
fn inflateStd(frame: []const u8, output: []u8) ![]u8 {
    var history: [std.compress.flate.max_window_len]u8 = undefined;
    var input: std.Io.Reader = .fixed(frame);
    var decompress: std.compress.flate.Decompress = .init(&input, .zlib, &history);
    const length = try decompress.reader.readSliceShort(output);
    return output[0..length];
}

const Piece = struct {
    input: [fragments.Baker.maximum_input]u8,
    encoded: [fragments.bound(fragments.Baker.maximum_input)]u8,
    fragment: ?fragments.Fragment,
};

const patterns: [2][]const u8 = .{ "abcabcabcabcabcabc", "xxxxxxxxxxxxxxxxxx" };
/// Bytes without repeats code longer than nine bytes at every count.
const noise_pattern: [1][]const u8 = .{"q8Z!x#k2@Lp9&mW0^r"};

const Deflate = struct {
    /// Small streams end as fixed codes when those are shorter: some must.
    var fixed_frames: u32 = 0;
    /// Fails any allocation once the coders are made: nothing allocates after.
    bounded: std.testing.FailingAllocator,
    baker: fragments.Baker,
    decoder: fragments.Decoder,
    whole: deflate.Decoder,
    encoder: deflate.Encoder,
    repetitions: fragments.Repetitions(64),
    literal: fragments.Repetitions(9),
    pieces: *[pieces_max]Piece,
    output: []u8,
    plain: []u8,
    plain_len: usize,
    actual: []u8,
    /// Whole buffers and checksums are coded here, apart from the stream.
    spare: []u8,
    room: usize,
    scratch: [64]u8,
    stream: ?fragments.Stream,
    counter: fragments.Stream,

    fn driven(self: *Deflate) model.Model {
        return .{ .name = "deflate", .context = self, .begin = begin, .step = step, .check = check, .end = end };
    }

    fn of(context: *anyopaque) *Deflate {
        return @ptrCast(@alignCast(context));
    }

    fn begin(context: *anyopaque, _: model.Environment, source: *model.Source) !void {
        const self = of(context);
        const allocator = std.testing.allocator;
        self.bounded = .init(allocator, .{});
        const bounded = self.bounded.allocator();
        self.baker = try .init(bounded);
        self.decoder = try .init(bounded, fragments.bound(fragments.Baker.maximum_input));
        self.whole = try .init(bounded);
        self.encoder = try .init(bounded, @intCast(1 + source.below(9)));
        self.repetitions = try .init(bounded, &patterns, 26, &self.baker);
        self.literal = try .init(bounded, &noise_pattern, 26, &self.baker);
        self.bounded.fail_index = self.bounded.alloc_index;
        self.bounded.resize_fail_index = self.bounded.resize_index;
        self.pieces = try allocator.create([pieces_max]Piece);
        for (self.pieces) |*piece| piece.fragment = null;
        self.output = try allocator.alloc(u8, output_max);
        self.plain = try allocator.alloc(u8, plain_max);
        self.actual = try allocator.alloc(u8, plain_max);
        self.spare = try allocator.alloc(u8, 2 * 65_600);
        self.stream = null;
    }

    fn end(context: *anyopaque) void {
        const self = of(context);
        const allocator = std.testing.allocator;
        allocator.free(self.actual);
        allocator.free(self.spare);
        allocator.free(self.plain);
        allocator.free(self.output);
        allocator.destroy(self.pieces);
        self.literal.deinit();
        self.repetitions.deinit();
        self.encoder.deinit();
        self.whole.deinit();
        self.decoder.deinit();
        self.baker.deinit();
    }

    /// Noise, small alphabets in runs, repeats from far back, or another piece's bytes again,
    /// which makes any stale head of the baker an attractive match.
    fn fill(self: *Deflate, source: *model.Source, bytes: []u8) void {
        const kind = source.below(4);
        const alphabet = if (kind == 0) 256 else 1 + source.below(40);
        var value: u8 = 0;
        const other = &self.pieces[@intCast(source.below(pieces_max))];
        for (bytes, 0..) |*byte, at| {
            if (kind == 1 and at >= 3000) {
                byte.* = bytes[at - 3000 + source.below(2)];
                continue;
            }
            if (kind == 2 and other.fragment != null) {
                byte.* = other.input[at % other.fragment.?.decoded];
                continue;
            }
            if (source.below(4) == 0) value = @intCast(source.below(alphabet));
            byte.* = value;
        }
    }

    const Operation = enum { bake, append, literal, finish, whole, repeat, codes, checksum };
    const weights = [_]struct { Operation, u8 }{
        .{ .bake, 10 }, .{ .append, 16 }, .{ .literal, 16 }, .{ .finish, 6 }, .{ .whole, 3 }, .{ .repeat, 3 }, .{ .codes, 2 }, .{ .checksum, 2 },
    };

    fn draw(source: *model.Source) Operation {
        var total: u64 = 0;
        for (weights) |weight| total += weight[1];
        var at = source.below(total);
        for (weights) |weight| {
            if (at < weight[1]) return weight[0];
            at -= weight[1];
        }
        unreachable;
    }

    fn step(context: *anyopaque, source: *model.Source, note: *model.Note) !model.Outcome {
        const self = of(context);
        const operation = draw(source);
        note.print("{t}", .{operation});
        switch (operation) {
            .bake => {
                const piece = &self.pieces[@intCast(source.below(pieces_max))];
                const maximum = fragments.Baker.maximum_input;
                const length: usize = switch (source.below(4)) {
                    0 => 1 + source.below(96),
                    1 => maximum - source.below(2),
                    else => 1 + source.below(maximum),
                };
                piece.fragment = null;
                self.fill(source, piece.input[0..length]);
                // Near the end of the head positions, the tables clear and start over. Bases only rise.
                const late = std.math.maxInt(u32) - 2 * maximum - 20000;
                if (source.chance(2) and self.baker.state.base < late) self.baker.state.base = late;
                note.print(" {d} bytes", .{length});
                const fragment = try self.baker.encode(piece.input[0..length], &piece.encoded);
                try std.testing.expect(fragment.bytes.len <= fragments.bound(length));
                try std.testing.expect(fragment.bytes[fragment.bytes.len - 1] != 0);
                try std.testing.expectEqualSlices(u8, piece.input[0..length], try self.decoder.decode(fragment, self.actual));
                // One byte short of the exact size fails.
                try std.testing.expectError(error.NoSpaceLeft, self.baker.encode(piece.input[0..length], piece.encoded[0 .. fragment.bytes.len - 1]));
                piece.fragment = fragment;
            },
            .append => {
                const piece = &self.pieces[@intCast(source.below(pieces_max))];
                const fragment = piece.fragment orelse return .done;
                const stream = try self.open(source) orelse return .exhausted;
                if (self.plain_len + fragment.decoded > plain_max) return .done;
                stream.append(fragment) catch return self.ranOut(note);
                try self.counter.append(fragment);
                self.record(piece.input[0..fragment.decoded]);
            },
            .literal => {
                const stream = try self.open(source) orelse return .exhausted;
                const kind = source.below(4);
                const room = plain_max - self.plain_len;
                // Kept bytes past the end of the buffer by a little, so they move.
                const length = if (kind == 1) @min(room, stream.writer.buffer.len - stream.writer.end + 120) else source.below(@min(@as(usize, if (source.chance(50)) 300 else literal_max), room) + 1);
                const bytes = self.plain[self.plain_len..][0..length];
                note.print(" {d} bytes as {d}", .{ length, kind });
                switch (kind) {
                    0 => {
                        const value: u8 = @intCast(source.below(256));
                        @memset(bytes, value);
                        stream.writer.splatByteAll(value, length) catch return self.ranOut(note);
                        try self.counter.writer.splatByteAll(value, length);
                    },
                    1 => {
                        // Filled to near the end of its buffer first, so the bytes kept move.
                        const filler = if (source.chance(50)) @min(length, (stream.writer.buffer.len - stream.writer.end) -| source.below(40)) else 0;
                        @memset(bytes[0..filler], 0x37);
                        stream.writer.writeAll(bytes[0..filler]) catch return self.ranOut(note);
                        try self.counter.writer.writeAll(bytes[0..filler]);
                        var written = filler;
                        for (0..1 + source.below(3)) |_| {
                            const slice = stream.writer.writableSlicePreserve(8, @min(length - written, 40)) catch return self.ranOut(note);
                            for (slice) |*byte| byte.* = @intCast(source.below(256));
                            @memcpy(bytes[written..][0..slice.len], slice);
                            @memset(try self.counter.writer.writableSlicePreserve(8, slice.len), 1);
                            written += slice.len;
                        }
                        self.plain_len += written;
                        return .done;
                    },
                    else => {
                        // Runs of one byte, as light masks and uniform arrays are, or noise.
                        const value: u8 = @intCast(source.below(256));
                        for (bytes, 0..) |*byte, at| byte.* = if (kind == 2) @intCast(source.below(256)) else if (at % 50 < 40) value else @truncate(at);
                        stream.writer.writeAll(bytes) catch return self.ranOut(note);
                        try self.counter.writer.writeAll(bytes);
                    },
                }
                self.plain_len += length;
            },
            .finish => {
                const stream = if (self.stream) |*stream| stream else return .done;
                const plain = self.plain[0..self.plain_len];
                try std.testing.expectEqual(plain.len, stream.count());
                try std.testing.expectEqual(plain.len, self.counter.count());
                const frame = stream.finish() catch return self.ranOut(note);
                defer self.stream = null;
                try std.testing.expectEqual(std.hash.Adler32.hash(plain), stream.checksum);
                try std.testing.expectEqualSlices(u8, plain, try self.whole.decode(frame, self.actual));
                try std.testing.expectEqualSlices(u8, plain, try inflateStd(frame, self.actual));
                switch (frame[2] >> 1 & 3) {
                    // Kilobytes of codes always carry the header, and a handful never does.
                    1 => {
                        fixed_frames += 1;
                        try std.testing.expect(frame.len < 2000);
                    },
                    2 => try std.testing.expect(plain.len > 16 or self.room < output_max),
                    else => return error.UnexpectedBlock,
                }
            },
            .whole => {
                const length = source.pick(usize, &.{ 0, 1, 127, 256, 4096, 8192 });
                const raw = self.spare[0..length];
                for (raw) |*byte| byte.* = @intCast(source.below(256));
                const encoded = self.spare[8192..];
                const frame = try self.encoder.encode(raw, encoded);
                try std.testing.expectEqualSlices(u8, raw, try self.whole.decode(frame, self.actual));
                try std.testing.expectError(error.InvalidData, self.whole.decode(frame[0 .. frame.len - 1], self.actual));
                encoded[frame.len] = 0;
                try std.testing.expectError(error.InvalidData, self.whole.decode(encoded[0 .. frame.len + 1], self.actual));
            },
            .repeat => {
                const index = source.below(patterns.len);
                const count = 1 + source.below(26);
                var expected: [26 * 18]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&expected);
                try writer.splatBytesAll(patterns[index], count);
                const fragment = (try self.repetitions.get(index, count)).?;
                try std.testing.expect(fragment.bytes.len < fragment.decoded);
                try std.testing.expectEqualSlices(u8, writer.buffered(), try self.decoder.decode(fragment, self.actual));
                try std.testing.expectEqual(fragment.bytes.ptr, (try self.repetitions.get(index, count)).?.bytes.ptr);
                try std.testing.expectEqual(null, try self.literal.get(0, count));
            },
            .codes => {
                var counts: [fragments.literal_symbols]u64 = undefined;
                // Skewed counts force the limit, and zeros leave symbols without codes.
                const skew: u6 = if (source.chance(50)) 40 else 8;
                for (&counts) |*count| count.* = if (source.below(5) == 0) 0 else @as(u64, 1) << @intCast(source.below(skew));
                counts[0] = 1;
                counts[1] = 1;
                var lengths: [fragments.literal_symbols]u8 = undefined;
                fragments.huffmanLengths(&counts, &lengths, 13);
                var space: u64 = 0;
                for (counts, lengths) |count, length| {
                    try std.testing.expectEqual(count == 0, length == 0);
                    try std.testing.expect(length <= 13);
                    if (length != 0) space += @as(u64, 1) << @intCast(15 - length);
                }
                try std.testing.expectEqual(@as(u64, 1 << 15), space);
            },
            .checksum => {
                const offset = source.below(17);
                const length = source.pick(usize, &.{ 0, 1, 15, 16, 17, 31, 32, 63, 64, 127, 128, 255, 256, 5551, 5552, 5553, 65536 });
                const bytes = self.spare[offset..][0..length];
                for (bytes) |*byte| byte.* = @intCast(source.below(256));
                try std.testing.expectEqual(std.hash.Adler32.hash(bytes), deflate.checksum(bytes));
            },
        }
        return .done;
    }

    /// The stream being written, begun on a buffer of drawn room if there is none: a few bytes
    /// past the overhead, some kilobytes, or the most.
    fn open(self: *Deflate, source: *model.Source) !?*fragments.Stream {
        if (self.stream) |*stream| return stream;
        const room = switch (source.below(4)) {
            0 => fragments.stream_overhead - 1 + source.below(24),
            1 => fragments.stream_overhead + source.below(4096),
            else => output_max,
        };
        self.stream = fragments.Stream.begin(self.output[0..room]) catch |err| {
            try std.testing.expectEqual(error.WriteFailed, err);
            try std.testing.expect(room < fragments.stream_overhead);
            return null;
        };
        self.room = room;
        self.counter = .counter(&self.scratch);
        self.plain_len = 0;
        return &self.stream.?;
    }

    /// A stream out of room is dropped whole: nothing of it is read.
    fn ranOut(self: *Deflate, note: *model.Note) model.Outcome {
        note.print(" ran out at {d}", .{self.plain_len});
        self.stream = null;
        return .exhausted;
    }

    fn record(self: *Deflate, bytes: []const u8) void {
        @memcpy(self.plain[self.plain_len..][0..bytes.len], bytes);
        self.plain_len += bytes.len;
    }

    fn check(context: *anyopaque) !void {
        const self = of(context);
        try std.testing.expect(!self.bounded.has_induced_failure);
        if (self.stream) |*stream| try std.testing.expectEqual(self.plain_len, stream.count());
    }
};

test "fragments and streams decode to the bytes they stand for, through running out of room" {
    const state = try std.testing.allocator.create(Deflate);
    defer std.testing.allocator.destroy(state);
    try model.seeds(state.driven(), .{ .seeds = 6, .steps = 320, .reach = &.{ .done, .exhausted } });
    try std.testing.expect(Deflate.fixed_frames > 0);
}
