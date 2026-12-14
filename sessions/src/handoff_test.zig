const std = @import("std");
const network = @import("networking");
const engine = @import("engine.zig");
const protocol = @import("protocol.zig");
const handoff = @import("handoff.zig");
const framing = @import("framing.zig");
const routes = @import("router.zig");
const Profiles = @import("profiles.zig").Profiles;

// The released encoding of a connection in a reload's connections list: each field is its tag,
// its length and its value, and a list ends with tag 0. New state is a new tag, so these bytes stay
// valid for every later build.
const frozen_fields =
    "\x01\x00\x04\x00\x00\x00" ++ "\x64\x00\x00\x00" ++ // descriptor 100
    "\x02\x00\x04\x00\x00\x00" ++ "\x04\x03\x00\x00" ++ // protocol 772
    "\x03\x00\x08\x00\x00\x00" ++ "\x08\x07\x06\x05\x04\x03\x02\x01" ++ // codec format
    "\x04\x00\x01\x00\x00\x00" ++ "\xcc" ++ // codec state
    "\x05\x00\x10\x00\x00\x00" ++ "\x00\xff\xee\xdd\xcc\xbb\xaa\x99\x88\x77\x66\x55\x44\x33\x22\x11" ++ // uuid
    "\x06\x00\x05\x00\x00\x00" ++ "alice" ++
    "\x07\x00\x02\x00\x00\x00" ++ "in" ++
    "\x08\x00\x03\x00\x00\x00" ++ "out";
const frozen_end = "\x00\x00\x00\x00\x00\x00";
const frozen_profile =
    "\x01\x00\x01\x00\x00\x00" ++ "\x7f" ++ // skin parts
    "\x02\x00\x03\x00\x00\x00" ++ "tex" ++
    "\x03\x00\x02\x00\x00\x00" ++ "sg" ++
    "\x04\x00\x01\x00\x00\x00" ++ "\x0c" ++ // view distance
    frozen_end;

/// A connections list holding one connection of these fields.
fn connections(comptime record: []const u8) []const u8 {
    return "\x01\x00" ++ std.mem.toBytes(std.mem.nativeToLittle(u32, record.len)) ++ record ++ frozen_end;
}

const frozen_connection = connections(frozen_fields ++ frozen_end);
const frozen_profiled_connection = connections(frozen_fields ++ "\x09\x00\x25\x00\x00\x00" ++ frozen_profile ++ frozen_end);

const Endpoint = struct {
    pub const Connection = u8;
    pub const Protocols = struct { values: [1]protocol.Protocol = .{.{ .number = 772 }} };
    pub const Workspaces = struct { failure: ?anyerror = null, framed_length: ?usize = null };
    pub fn initWorkspaces(_: std.mem.Allocator) !Workspaces {
        return .{};
    }
    pub fn deinitWorkspaces(_: *Workspaces) void {}
    pub fn needsDecoded(threshold: ?usize) bool {
        return threshold != null;
    }
    pub fn init(number: i32, intent: protocol.Handshake.Intent) !Connection {
        if (number != 772 or intent != .login) return error.UnexpectedHandshake;
        return 0xff;
    }
    pub fn save(value: *const Connection, bytes: []u8) ![]const u8 {
        bytes[0] = value.*;
        return bytes[0..1];
    }
    pub fn resumeFormat(_: *const Connection) u64 {
        return 0x0102030405060708;
    }
    pub fn restore(number: i32, format: u64, bytes: []const u8) !Connection {
        if (number != 772 or format != 0x0102030405060708 or bytes.len != 1) return error.InvalidResume;
        return bytes[0];
    }
    pub fn encrypted(value: *const Connection) bool {
        return value.* != 0xff;
    }
    pub fn compressed(value: *const Connection) bool {
        return value.* == 0xfe;
    }
    pub fn clear(_: *Connection) void {}
    pub fn send(connection: *Connection, bytes: []u8) void {
        for (bytes) |*byte| {
            byte.* ^= connection.*;
            connection.* +%= 1;
        }
    }
    pub fn receive(value: *Connection, bytes: []u8) void {
        if (value.* == 0xff) return;
        for (bytes) |*byte| byte.* ^= 0x5a;
    }
    pub fn frame(_: ?*const Connection, bytes: []const u8, maximum: usize) !protocol.Frame {
        const parsed = try framing.frame(bytes, maximum);
        return .{ .body = parsed.body, .length = parsed.length };
    }
    pub fn playBorrowed(_: *const Connection) bool {
        return true;
    }
    pub fn decode(_: *Connection, _: *Workspaces, bytes: []const u8, _: []u8, _: ?usize) ![]const u8 {
        return bytes;
    }
    pub const Stream = struct { connection: *Connection, bytes: []u8 };
    pub fn encryptStreams(streams: []const Stream) void {
        for (streams) |stream| send(stream.connection, stream.bytes);
    }
    pub fn sharedFrame(_: i32, workspaces: *Workspaces, storage: []u8, length: usize, _: ?usize, _: []u8) ![]const u8 {
        if (workspaces.failure) |failure| return failure;
        return storage[framing.headroom..][0 .. workspaces.framed_length orelse length];
    }
    pub const Bootstrap = struct {
        pub fn control(packet: protocol.Packet, _: []u8) !protocol.Fragments {
            return .{ .first = switch (packet) {
                .buffered => |value| value.storage[framing.headroom..][0..value.length],
                .borrowed => |bytes| bytes,
            } };
        }
    };
    pub fn control(value: *Connection, _: *Workspaces, packet: protocol.Packet, output: []u8, _: ?usize) !protocol.Fragments {
        const result = try Bootstrap.control(packet, output);
        if (encrypted(value)) send(value, @constCast(result.first));
        return result;
    }
    pub fn advance(comptime ObserverType: type, _: *Connection, event: protocol.Event, context: protocol.Context(ObserverType)) !?[]const u8 {
        switch (event) {
            .restore => context.observer.restored += 1,
            .admitted => |rejection| context.state.phase = if (rejection == null) .attaching else .rejected,
            .poll => {
            },
            .packet => |bytes| if (context.state.phase == .negotiating) {
                @memcpy(context.output[0..bytes.len], bytes);
                return context.output[0..bytes.len];
            },
            .disconnect => {
                context.output[0] = 0;
                return context.output[0..1];
            },
            else => return error.UnexpectedEvent,
        }
        return null;
    }
};

const Observer = struct {
    restored: usize = 0,
    payloads: [2][]const u8 = @splat(&.{}),
    pub fn closed(_: *Observer, _: network.Handle) void {}
    pub fn handshake(_: *Observer, _: []const u8) !protocol.Handshake {
        return error.UnexpectedHandshake;
    }
    pub fn input(self: *Observer, handle: network.Handle, _: i32, packets: protocol.Packets) engine.Disposition {
        self.payloads[handle.index] = switch (packets) {
            .framed => |bytes| bytes,
            .packets => |values| values[0],
        };
        return .borrowed;
    }
    pub fn detached(_: *Observer, _: std.Io, _: network.Handle) bool {
        return true;
    }
    pub fn attached(_: *Observer, _: std.Io, _: protocol.Profile) bool {
        return true;
    }
    pub fn select(_: *Observer, _: protocol.Profile) routes.Route(usize) {
        return .{ .destination = 0 };
    }
    pub fn sent(_: *Observer, _: std.Io, _: network.Handle, _: usize) void {}
};

const Native = struct {
    receives: [2]?[]u8 = @splat(null),
    wake: ?*std.Io.Event = null,
    events: [2]network.Event = undefined,
    count: usize = 0,
    pub fn notify(self: *Native, io: std.Io) void {
        if (self.wake) |event| event.set(io);
    }
    pub fn queueReceive(self: *Native, _: std.Io, handle: network.Handle, bytes: []u8) network.QueueError!void {
        std.debug.assert(self.receives[handle.index] == null);
        self.receives[handle.index] = bytes;
    }
    pub fn queueSend(_: *Native, _: std.Io, _: network.Handle, _: []const std.posix.iovec_const) network.QueueError!void {}
    pub fn close(_: *Native, _: std.Io, _: network.Handle, _: network.CloseReason) void {
        unreachable;
    }
    pub fn releaseConnection(_: *Native, _: std.Io, _: network.Handle) void {}
    pub fn submit(_: *Native, _: std.Io) !void {}
    pub fn poll(self: *Native, _: std.Io, _: ?std.Io.Timeout, output: []network.Event) !usize {
        @memcpy(output[0..self.count], self.events[0..self.count]);
        defer self.count = 0;
        return self.count;
    }
    fn feed(self: *Native, index: usize, bytes: []const u8) void {
        self.feedMore(index, bytes, false);
    }
    fn feedMore(self: *Native, index: usize, bytes: []const u8, more: bool) void {
        const target = self.receives[index].?;
        std.debug.assert(bytes.len <= target.len);
        @memcpy(target[0..bytes.len], bytes);
        self.receives[index] = if (more) target[bytes.len..] else null;
        self.events[self.count] = .{ .received = .{ .handle = .{ .index = index, .generation = 1 }, .result = .{ .bytes = bytes.len, .more = more } } };
        self.count += 1;
    }
    pub fn pause(_: *Native, _: std.Io, _: bool) void {}
    pub fn paused(_: *Native) bool {
        return true;
    }
    pub fn listenerDescriptor(_: *Native) i32 {
        return 99;
    }
    pub fn descriptor(_: *Native, handle: network.Handle) i32 {
        return 100 + @as(i32, @intCast(handle.index));
    }
    pub fn adopt(_: *Native, fd: i32) !network.Handle {
        if (fd < 100 or fd >= 102) return error.InvalidResume;
        return .{ .index = @intCast(fd - 100), .generation = 1 };
    }
};

test "frozen sessions header preserves listener and compression encodings" {
    const listener = "\x01\x00\x04\x00\x00\x00" ++ "\x63\x00\x00\x00";
    const cases = comptime [_]struct { threshold: ?usize, bytes: []const u8 }{
        .{ .threshold = 256, .bytes = listener ++ "\x02\x00\x04\x00\x00\x00" ++ "\x00\x01\x00\x00" ++ frozen_end },
        // Uncompressed connections leave the threshold out.
        .{ .threshold = null, .bytes = listener ++ frozen_end },
    };
    inline for (cases) |case| {
        const header: handoff.Header = .{ .listener = 99, .compression_threshold = case.threshold };
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try header.write(&writer);
        try std.testing.expectEqualSlices(u8, case.bytes, writer.buffered());
        var reader: std.Io.Reader = .fixed(case.bytes ++ "connections");
        const restored = try handoff.Header.read(&reader);
        try std.testing.expectEqual(header.listener, restored.listener);
        try std.testing.expectEqual(header.compression_threshold, restored.compression_threshold);
        try std.testing.expectEqual(case.bytes.len, reader.seek);
    }
    // A field from a newer build is skipped; a header without a listener is refused.
    var reader: std.Io.Reader = .fixed("\x63\x00\x02\x00\x00\x00ab" ++ listener ++ frozen_end);
    try std.testing.expectEqual(@as(i32, 99), (try handoff.Header.read(&reader)).listener);
    reader = .fixed(frozen_end);
    try std.testing.expectError(error.InvalidResume, handoff.Header.read(&reader));
}

test "frozen session connection records read and write the established bytes" {
    try expectFrozenRecord(frozen_connection, false);
    try expectFrozenRecord(frozen_profiled_connection, true);
}

test "connection records skip fields from newer builds and require their identity" {
    const Engine = engine.Engine(Endpoint, Observer);
    const unknown = "\x63\x00\x05\x00\x00\x00" ++ "later";
    const cases = comptime [_]struct { bytes: []const u8, valid: bool }{
        // Unknown fields in the list, in the connection and in its profile.
        .{ .bytes = unknown ++ connections(frozen_fields ++ unknown ++ "\x09\x00\x18\x00\x00\x00" ++ unknown ++ "\x01\x00\x01\x00\x00\x00\x7f" ++ frozen_end ++ frozen_end), .valid = true },
        // Without the uuid.
        .{ .bytes = connections(frozen_fields[0..41] ++ frozen_fields[63..] ++ frozen_end), .valid = false },
    };
    inline for (cases) |case| {
        var profiles = try Profiles.init(std.testing.allocator, 1);
        defer profiles.deinit(std.testing.allocator);
        var native: Native = .{};
        const transport: network.Transport = .{ .context = &native, .vtable = undefined, .inheritance = network.Inheritance.init(Native, &native) };
        var observer: Observer = .{};
        var catalog: Endpoint.Protocols = .{};
        const owner = try Engine.init(std.testing.allocator, transport, .{ .connections = 1, .settings = .{ .buffer_bytes = 512, .max_pending_wire_bytes = 1024 }, .protocols = &catalog, .observer = &observer, .profiles = &profiles });
        defer {
            owner.setHandle(0, null);
            owner.deinit();
        }
        var reader: std.Io.Reader = .fixed(case.bytes);
        if (!case.valid) {
            try std.testing.expectError(error.InvalidResume, owner.readResume(std.testing.io, &reader, null));
            continue;
        }
        try owner.readResume(std.testing.io, &reader, null);
        try std.testing.expectEqual(case.bytes.len, reader.seek);
        try std.testing.expectEqualSlices(u8, "alice", owner.connections[0].state.name[0..owner.connections[0].state.name_len]);
        try std.testing.expectEqual(@as(u8, 0x7f), profiles.get(owner.connections[0].handle.?).skin_parts);
    }
}

fn expectFrozenRecord(comptime frozen: []const u8, comptime profiled: bool) !void {
    const Engine = engine.Engine(Endpoint, Observer);
    var profiles = try Profiles.init(std.testing.allocator, 1);
    defer profiles.deinit(std.testing.allocator);
    var native: Native = .{};
    const transport: network.Transport = .{ .context = &native, .vtable = undefined, .inheritance = network.Inheritance.init(Native, &native) };
    var observer: Observer = .{};
    var catalog: Endpoint.Protocols = .{};
    const owner = try Engine.init(std.testing.allocator, transport, .{
        .connections = 1,
        .settings = .{ .buffer_bytes = 512, .max_pending_wire_bytes = 1024 },
        .protocols = &catalog,
        .observer = &observer,
        .profiles = &profiles,
    });
    defer {
        owner.setHandle(0, null);
        owner.deinit();
    }

    var reader: std.Io.Reader = .fixed(frozen);
    try owner.readResume(std.testing.io, &reader, null);
    try std.testing.expectEqual(frozen.len, reader.seek);
    try std.testing.expectEqual(@as(usize, 1), observer.restored);
    const connection = &owner.connections[0];
    try std.testing.expectEqual(@as(i32, 772), connection.protocol.?.number);
    try std.testing.expectEqual(@as(u8, 0xcc), connection.lifecycle.?);
    try std.testing.expectEqual(@as(u128, 0x112233445566778899aabbccddeeff00), connection.state.uuid);
    try std.testing.expectEqualSlices(u8, "alice", connection.state.name[0..connection.state.name_len]);
    try std.testing.expectEqualSlices(u8, "in", owner.input[0..connection.input_end]);
    try std.testing.expectEqualSlices(u8, "out", connection.output);

    if (profiled) {
        const restored = profiles.get(connection.handle.?);
        try std.testing.expectEqual(@as(u8, 0x7f), restored.skin_parts);
        try std.testing.expectEqualStrings("tex", restored.textures().?.value);
        try std.testing.expectEqualStrings("sg", restored.textures().?.signature);
        try std.testing.expectEqual(@as(u8, 12), restored.view_distance);
    } else try std.testing.expect(profiles.get(connection.handle.?).textures() == null);

    owner.reloading = true;
    connection.parked = true;
    // What was read is written back byte for byte.
    var buffer: [frozen.len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try owner.writeResume(&writer);
    try std.testing.expectEqualSlices(u8, frozen, writer.buffered());
}

test "partial encrypted input waits for burst capacity and retains borrowed bytes" {
    const Engine = engine.Engine(Endpoint, Observer);
    var native: Native = .{};
    const transport: network.Transport = .{ .context = &native, .vtable = network.Transport.adapter(Native) };
    var observer: Observer = .{};
    var catalog: Endpoint.Protocols = .{};
    var memory: [128 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const owner = try Engine.init(fixed.allocator(), transport, .{
        .connections = 2,
        .settings = .{ .buffer_bytes = 4096, .connection_bytes = 512, .input_burst_slots = 1, .output_bytes = 4096, .max_pending_wire_bytes = 8192 },
        .protocols = &catalog,
        .observer = &observer,
    });
    defer {
        for (owner.connections, 0..) |*connection, index| {
            connection.receiving = false;
            connection.loan.store(false, .release);
            owner.releaseBuffers(index);
            owner.setHandle(index, null);
        }
        owner.deinit();
    }
    const assigned = fixed.end_index;
    for (owner.connections, 0..) |*connection, index| {
        owner.setHandle(index, .{ .index = @intCast(index), .generation = 1 });
        connection.protocol = &catalog.values[0];
        connection.lifecycle = 0;
        connection.state.phase = .play;
        connection.state.uuid = index + 1;
    }
    for (0..2) |index| owner.admit(index);
    var plaintext: [1002]u8 = @splat(7);
    plaintext[0] = 0xe8;
    plaintext[1] = 0x07;
    var wire = plaintext;
    for (&wire) |*byte| byte.* ^= 0x5a;
    owner.progress(std.testing.io);
    for (owner.configurations.slots) |*slot| try std.testing.expect(slot.state.load(.acquire) & 1 == 0);
    native.feed(0, wire[0..512]);
    try owner.receive(std.testing.io);
    owner.progress(std.testing.io);
    try std.testing.expect(owner.connections[0].input_burst != null);
    native.feed(1, wire[0..512]);
    try owner.receive(std.testing.io);
    owner.progress(std.testing.io);
    try std.testing.expect(!owner.connections[1].closing and !owner.connections[1].receiving);
    try std.testing.expect(owner.connections[1].input_burst == null);
    native.feed(0, wire[512..]);
    try owner.receive(std.testing.io);
    owner.progress(std.testing.io);
    try std.testing.expect(owner.connections[0].loan.load(.acquire));
    try std.testing.expectEqualSlices(u8, &plaintext, observer.payloads[0]);
    owner.progress(std.testing.io);
    try std.testing.expect(owner.connections[0].input_burst != null);
    owner.releaseInput(std.testing.io, owner.connections[0].handle.?);
    owner.progress(std.testing.io);
    owner.progress(std.testing.io);
    try std.testing.expect(owner.connections[0].input_burst == null);
    try std.testing.expect(owner.connections[1].input_burst != null);
    native.feed(1, wire[512..]);
    try owner.receive(std.testing.io);
    owner.progress(std.testing.io);
    try std.testing.expectEqualSlices(u8, &plaintext, observer.payloads[1]);
    owner.releaseInput(std.testing.io, owner.connections[1].handle.?);
    owner.progress(std.testing.io);
    try std.testing.expect(owner.connections[1].input_burst == null);
    try std.testing.expectEqual(assigned, fixed.end_index);
}
test "resume rejects duplicate identities and preserves ownership of preceding records" {
    const Engine = engine.Engine(Endpoint, Observer);
    var native: Native = .{};
    var observer: Observer = .{};
    var catalog: Endpoint.Protocols = .{};
    const transport: network.Transport = .{ .context = &native, .vtable = network.Transport.adapter(Native), .inheritance = network.Inheritance.init(Native, &native) };
    const owner = try Engine.init(std.testing.allocator, transport, .{ .connections = 2, .settings = .{ .buffer_bytes = 512, .max_pending_wire_bytes = 1024 }, .protocols = &catalog, .observer = &observer });
    defer {
        for (0..2) |index| {
            owner.releaseBuffers(index);
            owner.setHandle(index, null);
        }
        owner.deinit();
    }
    // Two connections with the same uuid on different sockets.
    const first = comptime connections(frozen_fields ++ frozen_end);
    const second = comptime connections("\x01\x00\x04\x00\x00\x00" ++ "\x65\x00\x00\x00" ++ frozen_fields[10..] ++ frozen_end);
    var reader: std.Io.Reader = .fixed(first[0 .. first.len - frozen_end.len] ++ second);
    try std.testing.expectError(error.InvalidResume, owner.readResume(std.testing.io, &reader, null));
    try std.testing.expectEqual(@as(usize, 1), owner.admitted);

    try std.testing.expectEqual(@as(usize, 0), owner.admittedAs(owner.connections[0].state.uuid).?);
}
