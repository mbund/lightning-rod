const std = @import("std");
const network = @import("networking");
const SocketTransport = @import("transport_ring.zig").Ring;

/// Events of the transport once it has any, or once it paused with none.
fn collect(transport: *SocketTransport, io: std.Io, deadline: std.Io.Clock.Timestamp, events: []network.Event) !usize {
    while (true) {
        const count = try transport.poll(io, events);
        if (count != 0 or transport.paused()) return count;
        if (std.Io.Clock.Timestamp.now(io, deadline.clock).raw.nanoseconds >= deadline.raw.nanoseconds) return error.Timeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "owner socket operations return every loan before descriptor handoff" {
    try pauseAndResume(std.testing.io);
}

fn pauseAndResume(io: std.Io) !void {
    for ([_]bool{ false, true }) |submitted| {
        var sockets: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK | std.os.linux.SOCK.CLOEXEC, 0, &sockets)));
        defer _ = std.os.linux.close(sockets[1]);
        const capacity: c_int = 4096;
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.setsockopt(sockets[0], std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&capacity), @sizeOf(c_int))));
        var transport = try SocketTransport.init(std.testing.allocator, io, .{ .connections = 2, .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } });
        defer transport.deinit(io);
        const handle = try transport.adopt(sockets[0]);
        try std.testing.expectError(error.InvalidDescriptor, transport.adopt(transport.listenerDescriptor()));
        try std.testing.expectError(error.InvalidDescriptor, transport.adopt(sockets[0]));
        const descriptor_flags = std.posix.system.fcntl(sockets[0], std.posix.F.GETFD, @as(usize, 0));
        try std.testing.expectEqual(.SUCCESS, std.posix.errno(descriptor_flags));
        try std.testing.expect(descriptor_flags & std.posix.FD_CLOEXEC != 0);
        var input: [32]u8 = undefined;
        var output: [256 * 1024]u8 = @splat(23);
        try transport.queueReceive(io, handle, &input);
        try transport.queueSend(io, handle, &.{.{ .base = &output, .len = output.len }});
        if (submitted) {
            try transport.submit(io);
        }
        transport.pause(io, true);
        var receives: usize = 0;
        var sends: usize = 0;
        var sent: usize = 0;
        var events: [16]network.Event = undefined;
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
        while (!transport.paused()) {
            const count = try collect(&transport, io, deadline, &events);
            for (events[0..count]) |event| switch (event) {
                .received => |completion| {
                    receives += 1;
                    try std.testing.expectEqual(@as(?i32, @backingInt(std.posix.E.CANCELED)), completion.result.errno);
                },
                .sent => |completion| {
                    sends += 1;
                    sent += completion.result.bytes;
                    if (completion.result.errno) |err| try std.testing.expectEqual(@backingInt(std.posix.E.CANCELED), err);
                },
                else => return error.UnexpectedConnectionEvent,
            };
        }
        try std.testing.expectEqual(@as(usize, 1), receives);
        try std.testing.expectEqual(@as(usize, 1), sends);
        try std.testing.expect(sent < output.len);
        try std.testing.expectEqual(sockets[0], transport.descriptor(handle));
        var observed: usize = 0;
        var bytes: [16 * 1024]u8 = undefined;
        while (true) {
            const count = std.os.linux.read(sockets[1], &bytes, bytes.len);
            switch (std.os.linux.errno(count)) {
                .AGAIN => break,
                .INTR => continue,
                .SUCCESS => {},
                else => return error.ReadFailure,
            }
            try std.testing.expect(count != 0);
            try std.testing.expect(std.mem.allEqual(u8, bytes[0..count], 23));
            observed += count;
        }
        try std.testing.expectEqual(sent, observed);
        transport.pause(io, false);
        try transport.queueReceive(io, handle, &input);
        try std.testing.expectEqual(@as(usize, 6), std.os.linux.write(sockets[1], "resume", 6));
        try transport.submit(io);
        var received = false;
        while (!received) {
            const count = try collect(&transport, io, deadline, &events);
            for (events[0..count]) |event| switch (event) {
                .received => |completion| {
                    try std.testing.expectEqual(@as(?i32, null), completion.result.errno);
                    try std.testing.expectEqualStrings("resume", input[0..completion.result.bytes]);
                    received = true;
                },
                else => return error.UnexpectedConnectionEvent,
            };
        }
        // Engine shutdown may repeat close until its queued notification is read.
        transport.close(io, handle, .local_close);
        transport.close(io, handle, .local_close);
        try transport.submit(io);
        transport.close(io, handle, .local_close);
        try transport.submit(io);
        var closed = false;
        while (!closed) {
            const count = try collect(&transport, io, deadline, &events);
            for (events[0..count]) |event| switch (event) {
                .received => |completion| {
                    try std.testing.expect(!completion.result.more);
                    try std.testing.expectEqual(@as(?i32, @backingInt(std.posix.E.CANCELED)), completion.result.errno);
                },
                .closed => closed = true,
                else => return error.UnexpectedConnectionEvent,
            };
        }
        // A new socket may reuse the descriptor before the engine releases the
        // old closed handle. Only live descriptor ownership prevents adoption.
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.dup3(sockets[1], sockets[0], 0)));
        const replacement = try transport.adopt(sockets[0]);
        try std.testing.expect(replacement.index != handle.index);
        transport.releaseConnection(io, handle);
    }
}

test "handoff preserves a successful kernel completion before transport collection" {
    const io = std.testing.io;
    const Direction = enum { receive, send };
    for ([_]Direction{ .receive, .send }) |direction| {
        var sockets: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC, 0, &sockets)));
        defer _ = std.os.linux.close(sockets[1]);
        const capacity: c_int = 4096;
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.setsockopt(sockets[0], std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&capacity), @sizeOf(c_int))));
        var transport = try SocketTransport.init(std.testing.allocator, io, .{ .connections = 2, .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } });
        defer transport.deinit(io);
        transport.accepting = false;
        const handle = try transport.adopt(sockets[0]);
        var input: [32]u8 = undefined;
        var output: [16 * 1024]u8 = @splat(23);
        var fill: [4096]u8 = @splat(7);
        var filled: usize = 0;
        if (direction == .send) {
            while (true) {
                const count = std.os.linux.sendto(sockets[0], &fill, fill.len, std.posix.MSG.DONTWAIT | std.posix.MSG.NOSIGNAL, null, 0);
                switch (std.os.linux.errno(count)) {
                    .SUCCESS => filled += count,
                    .AGAIN => break,
                    .INTR => continue,
                    else => return error.FillSocket,
                }
            }
            try transport.queueSend(io, handle, &.{.{ .base = &output, .len = output.len }});
        } else try transport.queueReceive(io, handle, &input);
        try transport.submit(io);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
        if (direction == .receive) {
            try std.testing.expectEqual(@as(usize, 12), std.os.linux.write(sockets[1], "handoff-recv", 12));
        } else {
            var remaining = filled;
            while (remaining != 0) {
                const count = std.os.linux.recvfrom(sockets[1], &fill, @min(fill.len, remaining), std.posix.MSG.DONTWAIT, null, null);
                if (std.os.linux.errno(count) == .INTR) continue;
                try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(count));
                try std.testing.expect(count != 0);
                remaining -= count;
            }
        }
        var descriptors = [_]std.posix.pollfd{.{ .fd = transport.ring.fd, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 1), std.os.linux.poll(&descriptors, descriptors.len, 2000));
        try std.testing.expect(transport.ring.cq_ready() != 0);
        transport.pause(io, true);
        var events: [16]network.Event = undefined;
        const count = try collect(&transport, io, deadline, &events);
        try std.testing.expectEqual(@as(usize, 1), count);
        const completion = switch (events[0]) {
            .received, .sent => |value| value,
            else => return error.UnexpectedConnectionEvent,
        };
        try std.testing.expectEqual(@as(?i32, null), completion.result.errno);
        try std.testing.expect(completion.result.bytes > 0);
        if (direction == .receive) {
            try std.testing.expectEqualStrings("handoff-recv", input[0..completion.result.bytes]);
        } else {
            var observed: usize = 0;
            while (true) {
                const received = std.os.linux.recvfrom(sockets[1], &fill, fill.len, std.posix.MSG.DONTWAIT, null, null);
                switch (std.os.linux.errno(received)) {
                    .SUCCESS => {},
                    .AGAIN => break,
                    .INTR => continue,
                    else => return error.ReadSocket,
                }
                try std.testing.expect(received != 0);
                try std.testing.expect(std.mem.allEqual(u8, fill[0..received], 23));
                observed += received;
            }
            try std.testing.expectEqual(completion.result.bytes, observed);
        }
    }
}

test "fatal transport cleanup cancels submitted loans without polling" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |submitted| {
        var sockets: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK | std.os.linux.SOCK.CLOEXEC, 0, &sockets)));
        defer _ = std.os.linux.close(sockets[1]);
        var transport = try SocketTransport.init(std.testing.allocator, io, .{ .connections = 2, .address = .{ .ip4 = .loopback(0) } });
        defer transport.deinit(io);
        const handle = try transport.adopt(sockets[0]);
        var input: [32]u8 = @splat(0);
        var output: [256 * 1024]u8 = @splat(7);
        try transport.queueReceive(io, handle, &input);
        try transport.queueSend(io, handle, &.{.{ .base = &output, .len = output.len }});
        if (submitted) try transport.submit(io);
        transport.abort();
        @memset(&input, 23);
        @memset(&output, 42);
        try std.testing.expect(transport.aborted);
    }
}

test "a small submission ring drains a larger batch without losing canceled loans" {
    const io = std.testing.io;
    const count = 8;
    var transport = try SocketTransport.init(std.testing.allocator, io, .{ .connections = count, .ring_entries = 4, .address = .{ .ip4 = .loopback(0) } });
    defer transport.deinit(io);
    var peers: [count]std.posix.fd_t = @splat(-1);
    defer for (peers) |peer| if (peer >= 0) {
        _ = std.os.linux.close(peer);
    };
    var input: [count][1]u8 = undefined;
    var vectors: [count]std.posix.iovec_const = undefined;
    var handles: [count]network.Handle = undefined;
    const output = "x";
    for (&peers, &input, &vectors, &handles, 0..) |*peer, *bytes, *vector, *handle, index| {
        var sockets: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK | std.os.linux.SOCK.CLOEXEC, 0, &sockets)));
        peer.* = sockets[1];
        handle.* = try transport.adopt(sockets[0]);
        vector.* = .{ .base = output.ptr, .len = output.len };
        try transport.queueReceive(io, handle.*, bytes);
        try transport.queueSend(io, handle.*, vectors[index..][0..1]);
    }
    try transport.submit(io);
    transport.pause(io, true);
    var received: [count]bool = @splat(false);
    var sent: [count]bool = @splat(false);
    var events: [count * 2]network.Event = undefined;
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
    while (!transport.paused()) {
        const ready = try collect(&transport, io, deadline, &events);
        for (events[0..ready]) |event| switch (event) {
            .received => |completion| {
                try std.testing.expect(!received[completion.handle.index]);
                received[completion.handle.index] = true;
            },
            .sent => |completion| {
                try std.testing.expect(!sent[completion.handle.index]);
                sent[completion.handle.index] = true;
            },
            else => return error.UnexpectedEvent,
        };
    }
    for (received, sent, handles) |read, write, handle| {
        try std.testing.expect(read and write);
        try std.testing.expect(transport.descriptor(handle) >= 0);
    }
}
