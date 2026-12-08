const std = @import("std");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;

test "embedded registry preparation matches runtime validation and packet encoding" {
    inline for (protocols.implementations) |Version| {
        var embedded = try Version.RegistryProvider.init(std.testing.failing_allocator);
        defer embedded.deinit(std.testing.failing_allocator);
        var runtime = try Version.RegistryProvider.Builder.read(std.testing.allocator, Version.protocol_number, Version.registry_snapshot, Version.minecraft_name);
        defer runtime.deinit(std.testing.allocator);
        try std.testing.expectEqual(runtime.protocol_number, embedded.protocol_number);
        try std.testing.expectEqual(runtime.packets.values.len, embedded.packets.values.len);
        for (runtime.packets.values, embedded.packets.values) |expected, actual|
            try std.testing.expectEqualSlices(u8, expected.bytes, actual.bytes);
        try std.testing.expectEqualStrings(runtime.core_version.?, embedded.core_version.?);
        try std.testing.expectEqual(runtime.known.values.len, embedded.known.values.len);
        for (runtime.known.values, embedded.known.values) |expected, actual|
            try std.testing.expectEqualSlices(u8, expected.bytes, actual.bytes);
        try std.testing.expectEqual(runtime.registries.len, embedded.registries.len);
        for (runtime.registries, embedded.registries) |expected, actual| {
            try std.testing.expectEqualStrings(expected.name, actual.name);
            try std.testing.expectEqual(expected.entries.len, actual.entries.len);
            for (expected.entries, actual.entries) |name, prepared| try std.testing.expectEqualStrings(name, prepared);
        }
    }
}

const Observer = struct {
    configurations: usize = 0,
    closed_connections: usize = 0,

    pub fn closed(self: *Observer, _: sessions.Handle) void {
        self.closed_connections += 1;
    }

    pub fn handshake(_: *Observer, _: []const u8) !sessions.protocol.Handshake {
        return error.UnexpectedHandshake;
    }
    pub fn status(_: *Observer, _: i32, _: []const u8, _: []u8) !?[]const u8 {
        return error.UnexpectedStatus;
    }
    pub fn login(_: *Observer, _: std.Io, _: sessions.Handle, _: *sessions.protocol.State, _: i32, _: sessions.PhaseEvent, _: []u8) !sessions.LoginStep {
        return error.UnexpectedLogin;
    }
    pub fn configuration(self: *Observer, _: std.Io, _: sessions.Handle, _: *sessions.protocol.State, _: i32, event: sessions.PhaseEvent, _: []u8) !sessions.ConfigurationStep {
        try std.testing.expectEqual(sessions.PhaseEvent.begin, event);
        self.configurations += 1;
        return .done;
    }
    pub fn play(_: *Observer, _: sessions.Profile, _: sessions.protocol.PlayEvent, _: []u8) !?[]const u8 {
        return error.UnexpectedPlay;
    }
    pub fn sessionInput(_: *Observer, comptime phase: sessions.InputPhase, _: sessions.Profile, _: std.Io, _: i96, _: []const u8, _: []u8) !sessions.InputEffect(phase) {
        return error.UnexpectedSessionInput;
    }
};

const PausedTransport = struct {
    pub fn pause(_: *PausedTransport, _: std.Io, _: bool) void {}
    pub fn paused(_: *PausedTransport) bool {
        return true;
    }
    pub fn listenerDescriptor(_: *PausedTransport) i32 {
        return 99;
    }
    pub fn descriptor(_: *PausedTransport, _: sessions.Handle) i32 {
        return 100;
    }
    pub fn adopt(_: *PausedTransport, descriptor_: i32) !sessions.Handle {
        try std.testing.expectEqual(@as(i32, 100), descriptor_);
        return .{ .index = 0, .generation = 1 };
    }
};

fn pendingOutput(comptime Version: type) !void {
    const Endpoint = sessions.Endpoint(.{Version}, Version.Bootstrap, struct { values: [1]sessions.Protocol });
    const Engine = sessions.Engine(Endpoint, Observer);
    const Transport = @FieldType(Engine, "networking");
    const Inheritance = std.meta.Child(@FieldType(Transport, "inheritance"));
    var paused: PausedTransport = .{};
    const transport: Transport = .{ .context = &paused, .vtable = undefined, .inheritance = Inheritance.init(PausedTransport, &paused) };
    var catalog: Endpoint.Protocols = .{ .values = .{.{ .number = Version.protocol_number }} };
    var observer: Observer = .{};
    const config: Engine.Configuration = .{ .connections = 1, .buffer_bytes = 1024, .max_packet = 1021, .max_pending_wire_bytes = 64 * 1024, .protocols = &catalog, .observer = &observer };
    const old = try Engine.init(std.testing.allocator, transport, config);
    defer {
        old.setHandle(0, null);
        old.deinit();
    }
    const connection = &old.connections[0];
    old.setHandle(0, .{ .index = 0, .generation = 1 });
    connection.protocol = &catalog.values[0];
    connection.state = .{ .phase = .negotiating, .uuid = 123, .name_len = 5 };
    @memcpy(connection.state.name[0..5], "alice");
    connection.lifecycle = try Endpoint.init(Version.protocol_number, .login);
    switch (connection.lifecycle.?) {
        inline else => |*value| {
            value.phase = .configuration_ack;
            value.wire.install(@splat(17));
        },
    }
    const lease = old.configurations.acquire().?;
    connection.control_burst = lease;
    connection.control_output = .initBuffer(lease.bytes);
    connection.control_output.items = lease.bytes[0 .. 32 * 1024];
    @memset(connection.control_output.items, 23);
    Endpoint.send(&connection.lifecycle.?, connection.control_output.items);
    const accepted = 123;
    const pending = try std.testing.allocator.dupe(u8, connection.control_output.items[accepted..]);
    defer std.testing.allocator.free(pending);
    connection.output = connection.control_output.items[accepted..];
    connection.output_control = true;
    old.reloading = true;
    try std.testing.expect(try old.park(std.testing.io));
    const queued = connection.saved_output.length;
    try std.testing.expect(queued > pending.len);

    var handoff = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer handoff.deinit();
    try old.writeResume(&handoff.writer);
    // The queued output is the connection's last field, ahead of the end of it and of the list.
    const list_ends = 2 * sessions.fields.end_bytes;
    try std.testing.expectEqualSlices(u8, pending, handoff.written()[handoff.written().len - list_ends - queued ..][0..pending.len]);
    const restored = try Engine.init(std.testing.allocator, transport, config);
    defer {
        restored.setHandle(0, null);
        restored.admitted = 0;
        restored.deinit();
    }
    var reader: std.Io.Reader = .fixed(handoff.written());
    try restored.readResume(std.testing.io, &reader, null);
    try std.testing.expectEqual(handoff.written().len, reader.seek);
    const resumed = &restored.connections[0];
    restored.reloading = true;
    try std.testing.expect(try restored.park(std.testing.io));
    var roundtrip = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer roundtrip.deinit();
    try restored.writeResume(&roundtrip.writer);
    try std.testing.expectEqualSlices(u8, handoff.written(), roundtrip.written());
    restored.restart(std.testing.io);

    var original_bytes: [16]u8 = @splat(42);
    var resumed_bytes = original_bytes;
    Endpoint.send(&connection.lifecycle.?, &original_bytes);
    Endpoint.send(&resumed.lifecycle.?, &resumed_bytes);
    try std.testing.expectEqualSlices(u8, &original_bytes, &resumed_bytes);

    var output: [128]u8 = undefined;
    var poll: sessions.protocol.Poll = .{};
    const context: sessions.protocol.Context(Observer) = .{ .connection = resumed.handle.?, .state = &resumed.state, .protocol = resumed.protocol.?, .output = &output, .io = std.testing.io, .now = 0, .poll = &poll, .reloading = false, .compression_threshold = null, .observer = &observer };
    var packet: [64]u8 = undefined;
    const finish = (try Version.Protocol.configuration.toServer.write(&packet).finish_configuration()).finish();
    try std.testing.expectEqual(null, try Endpoint.advance(Observer, &resumed.lifecycle.?, .{ .packet = finish }, context));
    const start = (try Version.Protocol.play.toServer.write(&packet).configuration_acknowledged()).finish();
    try std.testing.expectEqual(null, try Endpoint.advance(Observer, &resumed.lifecycle.?, .{ .packet = start }, context));
    const generated = (try Endpoint.advance(Observer, &resumed.lifecycle.?, .poll, context)).?;
    const header = try Version.Protocol.configuration.toClient.readHeader(generated);
    try std.testing.expectEqual(Version.Protocol.configuration.toClient.packetId(.finish_configuration), header.id);
    try std.testing.expectEqual(@as(usize, 1), observer.configurations);
    try std.testing.expectEqual(@as(usize, 0), observer.closed_connections);
}

test "reload retains encrypted partial output and restarts configuration without plugin state" {
    inline for (protocols.implementations) |Version| try pendingOutput(Version);
}

test "handoff phase tags have fixed encodings independent of internal enum order" {
    inline for (protocols.implementations) |Version| {
        const Connection = Version.Connection;
        try std.testing.expectEqual(@as(u64, 0xeb51a9d64068a63c), Connection.resume_format);
        const cases = [_]struct { phase: @FieldType(Connection, "phase"), tag: u8 }{
            .{ .phase = .before_ack, .tag = 0 },
            .{ .phase = .reconfiguration_ack, .tag = 1 },
            .{ .phase = .restart_finish_ack, .tag = 2 },
        };
        const end = "\x00\x00\x00\x00\x00\x00";
        for (cases) |case| {
            var connection = Connection.init(.login);
            connection.phase = case.phase;
            var output: [128]u8 = undefined;
            const encoded = try connection.save(&output);
            // The phase alone: uncompressed and unencrypted leave their fields out.
            const expected = "\x01\x00\x01\x00\x00\x00" ++ [_]u8{case.tag} ++ end;
            try std.testing.expectEqualSlices(u8, expected, encoded);
            const restored = try Connection.restore(expected);
            try std.testing.expectEqual(case.phase, restored.phase);
        }
        try std.testing.expectError(error.InvalidResume, Connection.restore("\x01\x00\x01\x00\x00\x00\xff" ++ end));
        try std.testing.expectError(error.InvalidResume, Connection.restore(end));
        var output: [128]u8 = undefined;
        var connection = Connection.init(.login);
        try std.testing.expectError(error.InvalidResume, connection.save(&output));
    }
}

test "frozen Minecraft handoff retains compression and independent cipher feedback" {
    // Phase, compression, secret, then each direction's place in its cipher stream, each a tagged field.
    const frozen = "\x01\x00\x01\x00\x00\x00\x02" ++ "\x02\x00\x01\x00\x00\x00\x01" ++
        "\x03\x00\x10\x00\x00\x00" ++ @as([16]u8, @splat(0x11)) ++
        "\x04\x00\x10\x00\x00\x00" ++ @as([16]u8, @splat(0x22)) ++
        "\x05\x00\x10\x00\x00\x00" ++ @as([16]u8, @splat(0x33)) ++
        "\x00\x00\x00\x00\x00\x00";
    inline for (protocols.implementations) |Version| {
        var connection = Version.Connection.init(.login);
        connection.phase = .restart_finish_ack;
        connection.wire.compressed = true;
        connection.wire.install(@splat(0x11));
        connection.wire.receive_cipher.?.feedback = @splat(0x22);
        connection.wire.send_cipher.?.feedback = @splat(0x33);
        var buffer: [128]u8 = undefined;
        try std.testing.expectEqualSlices(u8, frozen, try connection.save(&buffer));
        const restored = try Version.Connection.restore(frozen);
        try std.testing.expectEqual(connection.phase, restored.phase);
        try std.testing.expect(restored.wire.compressed);
        try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x11)), &restored.wire.receive_cipher.?.secret);
        try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x22)), &restored.wire.receive_cipher.?.feedback);
        try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x33)), &restored.wire.send_cipher.?.feedback);
        var original_output: [16]u8 = @splat(0x44);
        var restored_output = original_output;
        var resumed = restored;
        connection.send(&original_output);
        resumed.send(&restored_output);
        try std.testing.expectEqualSlices(u8, &original_output, &restored_output);
    }
}

test "configuration offers vanilla's pack and leaves out the data of entries a client holds" {
    const Catalog = protocols.Default;
    const Plugin = @import("session_configuration.zig").Plugin(Catalog);
    var catalog = try Catalog.init(std.testing.allocator);
    defer catalog.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var phases = try sessions.Phases.init(arena.allocator(), 1);
    const plugin = try Plugin.init(arena.allocator(), .{ .protocols = &catalog }, .{ .phases = &phases });
    inline for (Catalog.versions, 0..) |Version, index| {
        const prepared = &catalog.prepared[index];
        const version = prepared.core_version.?;
        const scope: sessions.PhaseScope = .{ .profile = .{ .connection = .{ .index = 0, .generation = 1 }, .protocol = Version.protocol_number, .uuid = 1, .name = "alice" }, .destination = null, .io = std.testing.io };
        var output: [512]u8 = undefined;
        for ([_]bool{ true, false }) |holds| {
            var state: Plugin.SessionConfigurationState = .{};
            const flags = try plugin.onConfiguration(scope, &state, .begin, &output);
            try std.testing.expectEqual(Version.Protocol.configuration.toClient.packetId(.update_enabled_features), (try Version.Protocol.configuration.toClient.readHeader(flags.send)).id);
            const offer = try plugin.onConfiguration(scope, &state, .poll, &output);
            const header = try Version.Protocol.configuration.toClient.readHeader(offer.send);
            try std.testing.expectEqual(Version.Protocol.configuration.toClient.packetId(.select_known_packs), header.id);
            try std.testing.expect(std.mem.indexOf(u8, offer.send, version) != null);
            try std.testing.expectEqual(sessions.ConfigurationStep.wait, try plugin.onConfiguration(scope, &state, .poll, &output));

            // The client replies with the packs it holds, the vanilla pack of this release or not.
            var reply: [64]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&reply);
            try writer.writeByte(@intCast(Version.Protocol.configuration.toServer.packetId(.select_known_packs)));
            try writer.writeByte(1);
            for ([_][]const u8{ "minecraft", "core", if (holds) version else "0.0" }) |text| {
                try writer.writeByte(@intCast(text.len));
                try writer.writeAll(text);
            }
            const expected = if (holds) prepared.known else prepared.packets;
            var step = try plugin.onConfiguration(scope, &state, .{ .packet = writer.buffered() }, &output);
            for (expected.values) |packet| {
                try std.testing.expectEqualSlices(u8, packet.bytes, step.send);
                step = try plugin.onConfiguration(scope, &state, .poll, &output);
            }
            try std.testing.expectEqual(sessions.ConfigurationStep.done, step);
        }
        // Without its data every registry packet is smaller, and only the tags stay whole.
        try std.testing.expectEqual(prepared.packets.values.len, prepared.known.values.len);
        var smaller: usize = 0;
        for (prepared.packets.values, prepared.known.values) |full, known| smaller += @intFromBool(known.bytes.len < full.bytes.len);
        try std.testing.expectEqual(prepared.packets.values.len - 1, smaller);
    }
}

test "rebuilt registries leave out only the entries still equal to vanilla's" {
    const Version = protocols.implementations[protocols.implementations.len - 1];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const vanilla = try Version.RegistryProvider.snapshot(allocator);
    var embedded = try Version.RegistryProvider.init(allocator);
    defer embedded.deinit(allocator);
    // Change one entry of the first synchronized registry, as a server's own content would.
    var changed = try allocator.dupe(Version.RegistryProvider.Builder.Registry, vanilla.registries);
    const target = for (changed, 0..) |registry, index| {
        if (registry.synchronized and registry.entries.len > 1) break index;
    } else unreachable;
    const entries = try allocator.dupe(Version.RegistryProvider.Builder.RegistryEntry, changed[target].entries);
    entries[0].nbt = entries[1].nbt;
    changed[target].entries = entries;
    var rebuilt = try Version.RegistryProvider.Builder.buildOver(allocator, Version.protocol_number, .{ .registries = changed, .tags = vanilla.tags }, vanilla, Version.minecraft_name);
    defer rebuilt.deinit(allocator);
    try std.testing.expectEqualStrings(Version.minecraft_name, rebuilt.core_version.?);
    var packet: usize = 0;
    for (changed, 0..) |registry, index| {
        if (!registry.synchronized) continue;
        const known = rebuilt.known.values[packet].bytes;
        if (index == target) {
            // The changed entry carries its data, the rest of the registry does not.
            try std.testing.expect(known.len > embedded.known.values[packet].bytes.len);
            try std.testing.expect(known.len < rebuilt.packets.values[packet].bytes.len);
        } else try std.testing.expectEqualSlices(u8, embedded.known.values[packet].bytes, known);
        packet += 1;
    }
}
