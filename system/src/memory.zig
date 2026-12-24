const std = @import("std");
const machine = @import("machine.zig");

pub const Memory = struct {
    const maximum_owners = 128;
    const Owner = struct {
        memory: *Memory,
        name: []const u8,
        bytes: usize = 0,
    };
    const Block = struct {
        next: ?*Block,
        previous: ?*Block = null,
        bytes: []u8,
        alignment: std.mem.Alignment,
        fixed: std.heap.FixedBufferAllocator,
        requests: ?*Request = null,
        live: usize = 0,
    };
    const Request = struct {
        next: ?*Request,
        free_previous: ?*Request = null,
        free_next: ?*Request = null,
        block: *Block,
        owner: *Owner,
        length: usize,
        capacity: usize,
        released: bool = false,

        fn payload(self: *Request) [*]u8 {
            const bytes: [*]u8 = std.mem.asBytes(self);
            return bytes + @sizeOf(Request);
        }
    };

    backing: std.mem.Allocator,
    io: std.Io,
    blocks: ?*Block = null,
    small: ?*Block = null,
    free_requests: ?*Request = null,
    reserved_bytes: usize = 0,
    assigned_bytes: usize = 0,
    owners: [maximum_owners]Owner = undefined,
    count: usize = 0,
    sealed: bool = false,
    mutex: std.Io.Mutex = .init,
    /// The pages the pools of the process share, made as the first asks, and how many if not what
    /// the machine has left: tests set it, so runs are alike on any machine.
    shared: ?Shared.Pool = null,
    budget: ?usize = null,

    pub const Shared = @import("pages.zig").Pages(64 * 1024);

    pub fn init(backing: std.mem.Allocator, io: std.Io) Memory {
        return .{ .backing = backing, .io = io };
    }

    pub fn deinit(self: *Memory) void {
        if (self.shared) |*pool| pool.deinit(self.backing);
        var next = self.blocks;
        while (next) |block| {
            next = block.next;
            self.backing.rawFree(block.bytes, block.alignment, @returnAddress());
        }
        self.* = undefined;
    }

    pub fn allocator(self: *Memory, comptime name: []const u8) std.mem.Allocator {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.sealed) @panic("memory owner registered after initialization");
        comptime std.debug.assert(name.len != 0);
        for (self.owners[0..self.count]) |*owner| {
            if (std.mem.eql(u8, owner.name, name)) return .{ .ptr = owner, .vtable = &Adapter.vtable };
        }
        std.debug.assert(self.count < self.owners.len);
        const owner = &self.owners[self.count];
        owner.* = .{ .memory = self, .name = name };
        self.count += 1;
        return .{ .ptr = owner, .vtable = &Adapter.vtable };
    }

    /// The pages every pool of the process draws on, each with what it is guaranteed. Room for as
    /// many as the machine has left as the first asks, the memory the kernel counts available or
    /// what the control group of the process has left if less, of which it takes only what the
    /// machine still has as it grows, looked at again as it does. Only pages taken are touched.
    pub fn pages(self: *Memory) !*Shared.Pool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.shared) |*pool| return pool;
        if (self.budget) |bytes| {
            self.shared = try .init(self.backing, bytes);
            return &self.shared.?;
        }
        const left = machine.memoryLeft(self.io) orelse return error.MemoryUnknown;
        const bytes = std.mem.alignBackward(usize, @intCast(@min(left.bytes, std.math.maxInt(u32) * Shared.page_bytes - 1)), Shared.page_bytes);
        std.log.info("event=page_budget bytes={d} bound={t}", .{ bytes, left.bound });
        self.shared = try .init(self.backing, bytes);
        self.shared.?.follow(self.io);
        return &self.shared.?;
    }

    pub fn seal(self: *Memory) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(!self.sealed);
        self.sealed = true;
        for (self.owners[0..self.count]) |owner|
            std.log.info("event=memory_reserved owner={s} bytes={d}", .{ owner.name, owner.bytes });
        std.log.info("event=memory_sealed scope=managed reserved_bytes={d} assigned_bytes={d} overhead_bytes={d}", .{ self.reserved_bytes, self.assigned_bytes, self.reserved_bytes - self.assigned_bytes });
    }

    const Adapter = struct {
        const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

        fn owner(raw: *anyopaque) *Owner {
            return @ptrCast(@alignCast(raw));
        }

        fn alloc(raw: *anyopaque, length: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
            const context = owner(raw);
            const memory = context.memory;
            memory.mutex.lockUncancelable(memory.io);
            defer memory.mutex.unlock(memory.io);
            if (memory.sealed) @panic("backing allocation after initialization");
            var available = memory.free_requests;
            while (available) |request| : (available = request.free_next) {
                if (request.capacity >= length and @intFromPtr(request.payload()) % alignment.toByteUnits() == 0) {
                    removeFree(memory, request);
                    const split = std.mem.alignForward(usize, @intFromPtr(request.payload()) + length, @alignOf(Request));
                    const end = @intFromPtr(request.payload()) + request.capacity;
                    if (split <= end and end - split >= @sizeOf(Request) + 16) {
                        const remainder: *Request = @ptrFromInt(split);
                        remainder.* = .{ .next = request.block.requests, .block = request.block, .owner = context, .length = 0, .capacity = end - split - @sizeOf(Request), .released = true };
                        request.block.requests = remainder;
                        insertFree(memory, remainder);
                        request.capacity = length;
                    }
                    request.owner = context;
                    request.length = length;
                    request.released = false;
                    request.block.live += 1;
                    context.bytes += length;
                    memory.assigned_bytes += length;
                    return request.payload();
                }
            }
            // Small objects must not pin large replaceable buffers.
            const dedicated = length > std.heap.pageSize() / 2;
            if (!dedicated) if (memory.small) |block| if (allocate(context, block, length, alignment, return_address)) |result| return result;
            const backing_alignment = alignment.max(.of(Block));
            const prefix = alignment.forward(@sizeOf(Block));
            const required = std.math.add(usize, prefix + @sizeOf(Request) + @alignOf(Request) - 1 + alignment.toByteUnits() - 1, length) catch return null;
            const page_size = std.heap.pageSize();
            const padded = std.math.add(usize, required, page_size - 1) catch return null;
            const size = std.mem.alignBackward(usize, padded, page_size);
            const bytes = (memory.backing.rawAlloc(size, backing_alignment, return_address) orelse return null)[0..size];
            const block: *Block = @ptrCast(@alignCast(bytes.ptr));
            block.* = .{ .next = memory.blocks, .bytes = bytes, .alignment = backing_alignment, .fixed = .init(bytes[prefix..]) };
            if (memory.blocks) |head| {
                std.debug.assert(head.previous == null);
                head.previous = block;
            }
            memory.blocks = block;
            if (!dedicated) memory.small = block;
            memory.reserved_bytes += size;
            return allocate(context, block, length, alignment, return_address) orelse unreachable;
        }

        fn allocate(context: *Owner, block: *Block, length: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
            const combined_alignment = alignment.max(.of(Request));
            const prefix = combined_alignment.forward(@sizeOf(Request));
            const total = std.math.add(usize, prefix, length) catch return null;
            const allocation = block.fixed.allocator().rawAlloc(total, combined_alignment, return_address) orelse return null;
            const payload = allocation + prefix;
            const request = header(payload);
            request.* = .{ .next = block.requests, .block = block, .owner = context, .length = length, .capacity = length };
            std.debug.assert(request.payload() == payload);
            std.debug.assert(@intFromPtr(payload) % alignment.toByteUnits() == 0);
            block.requests = request;
            block.live += 1;
            context.bytes += length;
            context.memory.assigned_bytes += length;
            return payload;
        }

        fn header(payload: [*]u8) *Request {
            // Alignment padding precedes the header, including in split holes.
            const bytes: []align(@alignOf(Request)) u8 = @alignCast((payload - @sizeOf(Request))[0..@sizeOf(Request)]);
            return std.mem.bytesAsValue(Request, bytes);
        }

        fn lookup(context: *Owner, bytes: []u8) *Request {
            const request = header(bytes.ptr);
            std.debug.assert(request.owner == context);
            std.debug.assert(!request.released and request.length == bytes.len);
            std.debug.assert(request.length <= request.capacity);
            return request;
        }

        fn insertFree(memory: *Memory, request: *Request) void {
            std.debug.assert(request.released);
            std.debug.assert(request.free_previous == null and request.free_next == null);
            request.free_next = memory.free_requests;
            if (memory.free_requests) |head| {
                std.debug.assert(head.free_previous == null);
                head.free_previous = request;
            }
            memory.free_requests = request;
        }

        fn removeFree(memory: *Memory, request: *Request) void {
            std.debug.assert(request.released);
            if (request.free_previous) |previous| {
                std.debug.assert(previous.free_next == request);
                previous.free_next = request.free_next;
            } else {
                std.debug.assert(memory.free_requests == request);
                memory.free_requests = request.free_next;
            }
            if (request.free_next) |next| {
                std.debug.assert(next.free_previous == request);
                next.free_previous = request.free_previous;
            }
            request.free_previous = null;
            request.free_next = null;
        }

        fn resize(raw: *anyopaque, bytes: []u8, _: std.mem.Alignment, length: usize, _: usize) bool {
            const memory = owner(raw).memory;
            memory.mutex.lockUncancelable(memory.io);
            defer memory.mutex.unlock(memory.io);
            if (memory.sealed) @panic("backing resize after initialization");
            const request = lookup(owner(raw), bytes);
            if (length > request.capacity) return false;
            memory.assigned_bytes = memory.assigned_bytes - request.length + length;
            request.owner.bytes = request.owner.bytes - request.length + length;
            request.length = length;
            return true;
        }

        fn remap(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, length: usize, return_address: usize) ?[*]u8 {
            return if (resize(raw, bytes, alignment, length, return_address)) bytes.ptr else null;
        }

        fn free(raw: *anyopaque, bytes: []u8, _: std.mem.Alignment, return_address: usize) void {
            const context = owner(raw);
            const memory = context.memory;
            memory.mutex.lockUncancelable(memory.io);
            defer memory.mutex.unlock(memory.io);
            const request = lookup(context, bytes);
            request.released = true;
            context.bytes -= request.length;
            memory.assigned_bytes -= request.length;
            const block = request.block;
            std.debug.assert(block.live > 0);
            block.live -= 1;
            insertFree(memory, request);
            if (block.live != 0) return;
            var available = block.requests;
            while (available) |entry| : (available = entry.next) removeFree(memory, entry);
            if (block.previous) |previous| {
                std.debug.assert(previous.next == block);
                previous.next = block.next;
            } else {
                std.debug.assert(memory.blocks == block);
                memory.blocks = block.next;
            }
            if (block.next) |next| {
                std.debug.assert(next.previous == block);
                next.previous = block.previous;
            }
            if (memory.small == block) memory.small = null;
            memory.reserved_bytes -= block.bytes.len;
            memory.backing.rawFree(block.bytes, block.alignment, return_address);
        }
    };
};

/// What the test's machine has left, as the kernel tells it.
fn leave(io: std.Io, bytes: usize) !void {
    var text: [64]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, "proc/meminfo", .{ .truncate = true });
    defer file.close(io);
    try file.writePositionalAll(io, try std.fmt.bufPrint(&text, "MemAvailable: {d} kB\n", .{bytes / 1024}), 0);
}

test "the pages of the process take only what the machine has left as they grow, and what is promised stays promised" {
    var deterministic: @import("deterministic_io.zig").DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const page = Memory.Shared.page_bytes;
    try std.Io.Dir.cwd().createDirPath(io, "proc");
    try leave(io, 64 * page);
    var memory: Memory = .init(std.heap.page_allocator, io);
    defer memory.deinit();
    const shared = try memory.pages();
    try std.testing.expectEqual(@as(usize, 64), shared.pageCount());
    var entities: Memory.Shared.Pool = undefined;
    var columns: Memory.Shared.Pool = undefined;
    try entities.begin(std.testing.allocator, .{ .name = "entities", .fixed = null, .shared = shared, .guaranteed = 16 * page });
    defer entities.deinit(std.testing.allocator);
    try columns.begin(std.testing.allocator, .{ .name = "columns", .fixed = null, .shared = shared, .guaranteed = 0 });
    defer columns.deinit(std.testing.allocator);
    // The rest of the machine takes most of what was left while the columns grow: past half of
    // what there was they look again, and stop where entities still have their guarantee.
    try leave(io, 8 * page);
    var taken: usize = 0;
    while (columns.take()) |_| taken += 1 else |_| {}
    try std.testing.expectEqual(@as(usize, 32), taken);
    // With nothing left on the machine, entities still have what they were promised.
    try leave(io, 0);
    for (0..16) |_| _ = try entities.take();
    try std.testing.expectError(error.MemoryExhausted, entities.take());
    // A page given back counts again, and memory the machine has again is taken again.
    columns.give(0);
    _ = try columns.take();
    try leave(io, 64 * page);
    _ = try columns.take();
    // A promise the machine cannot keep as it starts is refused, naming what is left.
    try leave(io, 0);
    var late: Memory.Shared.Pool = undefined;
    try std.testing.expectError(error.PageBudgetShort, late.begin(std.testing.allocator, .{ .name = "late", .fixed = null, .shared = shared, .guaranteed = page }));
}
