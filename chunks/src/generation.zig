const std = @import("std");
const builtin = @import("builtin");
const chunks = @import("chunks.zig");
const storage = @import("storage");
const metrics = @import("metrics");
const work = storage.system.work;
const Bell = storage.system.loop.Bell;
const Next = storage.system.loop.Next;
const Part = storage.system.loop.Part;

const assert = std.debug.assert;
const section_bytes = chunks.encoding.maximum_decoded_bytes;

pub const Priority = struct {
    urgency: enum { required, occupied, streaming } = .streaming,
    distance: u32 = 0,
    player: usize = 0,
};

pub const Interest = struct { world: chunks.World, x: i32, z: i32, radius: u32 };

pub const Generation = struct {
    const batch_max = chunks.Source.batch_max;
    pub const default_work: work.Limits = .{
        .guaranteed = .{ .operations = 1, .bytes = section_bytes },
        .burst = .{ .operations = batch_max - 1, .bytes = (batch_max - 1) * section_bytes },
    };
    const State = enum { free, queued, running, ready, consuming };
    const Slot = struct {
        state: State = .free,
        owner_previous: ?usize = null,
        owner_next: ?usize = null,
        previous: ?usize = null,
        next: ?usize = null,
        children: [2]?usize = .{ null, null },
        parent: ?usize = null,
        height: u8 = 1,
        section: chunks.Section = undefined,
        priority: Priority = .{},
        sequence: u64 = 0,
        result: anyerror!usize = 0,
        obsolete: bool = false,
        destination: []u8 = &.{},
        token: usize = 0,
    };
    const List = struct { head: ?usize = null, tail: ?usize = null };
    const Owner = struct { player: usize, list: List };

    /// Keep the destination pinned until completion, including canceled requests.
    pub const Request = struct { section: chunks.Section, destination: []u8, token: usize };
    pub const Update = struct { player: usize, interest: ?Interest };

    pub const Completion = struct {
        token: usize,
        sequence: u64,
        index: usize,
        section: chunks.Section,
        result: anyerror![]const u8,
    };

    io: std.Io,
    mutex: std.Io.Mutex = .init,
    slots: []Slot,
    free: []usize,
    free_count: usize,
    queued_count: usize = 0,
    waiting: ?usize = null,
    finished: List = .{},
    /// Each player with work queued, and its list: no more than the slots.
    owners: []Owner,
    owner_count: usize = 0,
    sequence: u64 = 0,
    last_player: usize = std.math.maxInt(usize),
    work_limits: work.Limits = default_work,
    ready_count: std.atomic.Value(usize) = .init(0),
    source: ?chunks.Source = null,
    /// Sections being generated, by a worker or by whoever waits.
    running_count: usize = 0,
    /// No more than a server has.
    workers: [Worker.count_max]?*Worker = @splat(null),
    completion: std.Io.Condition = .init,
    completion_version: u64 = 0,
    /// Rung as sections are done.
    notify: *Bell,
    generated: metrics.Counter,
    queued: metrics.Gauge,
    duration: metrics.Timer,
    cpu: metrics.Timer,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, capacity: usize, notify: *Bell, registry: *metrics.Registry) !*Generation {
        if (capacity == 0 or capacity > 65536) return error.InvalidGenerationCapacity;
        const self = try allocator.create(Generation);
        errdefer allocator.destroy(self);
        const slots = try allocator.alloc(Slot, capacity);
        errdefer allocator.free(slots);
        // Free until taken: a section is found among the slots taken.
        @memset(slots, .{});
        const free_slots = try allocator.alloc(usize, capacity);
        errdefer allocator.free(free_slots);
        const owners = try allocator.alloc(Owner, capacity);
        errdefer allocator.free(owners);
        self.* = .{
            .owners = owners,
            .io = io,
            .slots = slots,
            .free = free_slots,
            .free_count = capacity,
            .notify = notify,
            .generated = try registry.counter(.{ .name = "generation.sections", .description = "Completed terrain generation requests" }),
            .queued = try registry.gauge(.{ .name = "generation.pending", .description = "Owned generation requests and results" }),
            .duration = try registry.timer(.{ .name = "generation.batch", .description = "Process a generation batch" }),
            .cpu = try registry.timer(.{ .name = "generation.batch.cpu", .description = "Generation batch CPU time on the worker thread", .clock = .thread_cpu }),
        };
        for (self.slots, self.free, 0..) |*slot, *free, i| {
            slot.* = .{};
            free.* = capacity - i - 1;
        }
        return self;
    }

    pub fn setSource(self: *Generation, source: chunks.Source) void {
        assert(self.source == null);
        self.source = source;
    }

    pub fn configureWork(self: *Generation, limits: work.Limits) !void {
        assert(self.queued_count == 0);
        try limits.validate(self.slots.len, .{ .operations = 1, .bytes = section_bytes });
        if (limits.guaranteed.bytes < section_bytes) return error.InvalidWorkLimits;
        self.work_limits = limits;
    }

    pub fn promote(self: *Generation, sections: []const chunks.Section) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (sections) |section| if (self.slotOf(section)) |index| {
            var priority = self.slots[index].priority;
            priority.urgency = .required;
            self.prioritize(index, priority);
            self.slots[index].obsolete = false;
        };
    }

    pub fn update(self: *Generation, player: usize, interest: ?Interest) void {
        self.updateMany(&.{.{ .player = player, .interest = interest }});
    }

    pub fn updateMany(self: *Generation, updates: []const Update) void {
        if (updates.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var canceled = false;
        for (updates) |change| {
            const owned = (self.ownerOf(change.player) orelse continue).list;
            var current = owned.head;
            while (current) |index| {
                const slot = &self.slots[index];
                current = slot.owner_next;
                assert(slot.state != .free and slot.priority.player == change.player);
                if (slot.state == .consuming or slot.priority.urgency == .required) continue;
                if (change.interest) |view| {
                    const distance: u32 = @intCast(@max(@abs(@as(i64, slot.section.x) - view.x), @abs(@as(i64, slot.section.z) - view.z)));
                    if (view.world == slot.section.world and distance <= view.radius) {
                        slot.obsolete = false;
                        var priority = slot.priority;
                        priority.distance = distance;
                        priority.urgency = if (distance == 0) .occupied else .streaming;
                        self.prioritize(index, priority);
                        continue;
                    }
                }
                if (slot.state == .running) {
                    slot.obsolete = true;
                    slot.priority = .{ .player = change.player, .distance = std.math.maxInt(u32) };
                } else {
                    self.cancelLocked(index);
                    canceled = true;
                }
            }
        }
        if (canceled) self.signalCompletions();
        self.queued.set(self.slots.len - self.free_count);
    }

    /// The slot of a section asked for: the few slots there are, each looked at.
    pub fn slotOf(self: *const Generation, section: chunks.Section) ?usize {
        for (self.slots, 0..) |slot, index| if (slot.state != .free and std.meta.eql(slot.section, section)) return index;
        return null;
    }

    fn ownerOf(self: *Generation, player: usize) ?*Owner {
        for (self.owners[0..self.owner_count]) |*owner| if (owner.player == player) return owner;
        return null;
    }

    fn linkOwner(self: *Generation, index: usize) void {
        const slot = &self.slots[index];
        assert(slot.state != .free and slot.owner_previous == null and slot.owner_next == null);
        const list = if (self.ownerOf(slot.priority.player)) |owner| &owner.list else added: {
            self.owners[self.owner_count] = .{ .player = slot.priority.player, .list = .{} };
            self.owner_count += 1;
            break :added &self.owners[self.owner_count - 1].list;
        };
        slot.owner_previous = list.tail;
        if (list.tail) |tail| self.slots[tail].owner_next = index else list.head = index;
        list.tail = index;
    }

    fn unlinkOwner(self: *Generation, index: usize) void {
        const slot = &self.slots[index];
        const owner = self.ownerOf(slot.priority.player).?;
        const list = &owner.list;
        if (slot.owner_previous) |previous| self.slots[previous].owner_next = slot.owner_next else {
            assert(list.head == index);
            list.head = slot.owner_next;
        }
        if (slot.owner_next) |following| self.slots[following].owner_previous = slot.owner_previous else {
            assert(list.tail == index);
            list.tail = slot.owner_previous;
        }
        slot.owner_previous = null;
        slot.owner_next = null;
        if (list.head == null) {
            assert(list.tail == null);
            owner.* = self.owners[self.owner_count - 1];
            self.owner_count -= 1;
        }
    }

    pub fn submit(self: *Generation, requests: []const Request, priority: Priority) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var submitted: usize = 0;
        for (requests) |request| {
            const section = request.section;
            assert(request.destination.len == section_bytes);
            if (self.slotOf(section)) |index| {
                const slot = &self.slots[index];
                assert(slot.destination.ptr == request.destination.ptr and slot.token == request.token);
                if (slot.obsolete or @backingInt(priority.urgency) < @backingInt(slot.priority.urgency) or (priority.urgency == slot.priority.urgency and priority.distance < slot.priority.distance)) self.prioritize(index, priority);
                slot.obsolete = false;
                submitted += 1;
                continue;
            }
            if (self.free_count == 0) break;
            self.free_count -= 1;
            const index = self.free[self.free_count];
            assert(self.slots[index].state == .free);
            self.slots[index] = .{ .state = .queued, .section = section, .priority = priority, .sequence = self.sequence, .destination = request.destination, .token = request.token };
            self.linkOwner(index);
            self.enqueue(index);
            self.queued_count += 1;
            self.sequence += 1;
            submitted += 1;
        }
        self.queued.set(self.slots.len - self.free_count);
        if (submitted != 0) self.signalWork();
        return submitted;
    }

    fn cancelLocked(self: *Generation, index: usize) void {
        const slot = &self.slots[index];
        assert(slot.state == .queued or slot.state == .ready);
        if (slot.state == .queued) {
            self.dequeue(index);
            self.append(&self.finished, index);
            self.queued_count -= 1;
            _ = self.ready_count.fetchAdd(1, .release);
        }
        slot.state = .ready;
        slot.result = error.Obsolete;
    }

    fn signalCompletions(self: *Generation) void {
        self.completion_version += 1;
        self.completion.broadcast(self.io);
        self.notify.set(self.io);
    }

    pub fn take(self: *Generation, section: chunks.Section) ?Completion {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = self.slotOf(section) orelse return null;
        if (self.slots[index].state != .ready) return null;
        return self.claim(index);
    }

    pub fn next(self: *Generation) ?Completion {
        var completions: [1]Completion = undefined;
        return if (self.nextMany(&completions) == 0) null else completions[0];
    }

    pub fn nextMany(self: *Generation, completions: []Completion) usize {
        if (self.ready_count.load(.acquire) == 0) return 0;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        while (count < completions.len) : (count += 1) {
            const index = self.finished.head orelse break;
            completions[count] = self.claim(index);
        }
        assert(count <= completions.len);
        return count;
    }

    fn claim(self: *Generation, index: usize) Completion {
        const slot = &self.slots[index];
        assert(slot.state == .ready);
        self.remove(&self.finished, index);
        slot.state = .consuming;
        _ = self.ready_count.fetchSub(1, .release);
        return .{ .index = index, .token = slot.token, .sequence = slot.sequence, .section = slot.section, .result = if (slot.result) |length| slot.destination[0..length] else |err| err };
    }

    pub fn release(self: *Generation, completion: Completion) void {
        self.releaseMany(&.{completion});
    }

    pub fn releaseMany(self: *Generation, completions: []const Completion) void {
        if (completions.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (completions) |completion| {
            assert(completion.index < self.slots.len);
            const slot = &self.slots[completion.index];
            assert(slot.state == .consuming);
            assert(slot.sequence == completion.sequence and slot.token == completion.token);
            assert(std.meta.eql(slot.section, completion.section));
            self.releaseLocked(completion.index);
        }
        self.queued.set(self.slots.len - self.free_count);
    }

    fn append(self: *Generation, list: *List, index: usize) void {
        const slot = &self.slots[index];
        assert(slot.previous == null and slot.next == null);
        slot.previous = list.tail;
        if (list.tail) |tail| self.slots[tail].next = index else list.head = index;
        list.tail = index;
    }

    fn remove(self: *Generation, list: *List, index: usize) void {
        const slot = &self.slots[index];
        if (slot.previous) |previous| self.slots[previous].next = slot.next else {
            assert(list.head == index);
            list.head = slot.next;
        }
        if (slot.next) |following| self.slots[following].previous = slot.previous else {
            assert(list.tail == index);
            list.tail = slot.previous;
        }
        slot.previous = null;
        slot.next = null;
    }

    fn prioritize(self: *Generation, index: usize, priority: Priority) void {
        assert(self.slots[index].state != .free);
        if (std.meta.eql(self.slots[index].priority, priority)) return;
        const queued = self.slots[index].state == .queued;
        if (queued) self.dequeue(index);
        const moved = self.slots[index].priority.player != priority.player;
        if (moved) self.unlinkOwner(index);
        self.slots[index].priority = priority;
        if (moved) self.linkOwner(index);
        if (queued) self.enqueue(index);
    }

    fn height(self: *const Generation, index: ?usize) u8 {
        return if (index) |at| self.slots[at].height else 0;
    }

    fn refresh(self: *Generation, index: usize) void {
        const slot = &self.slots[index];
        assert(slot.state == .queued);
        slot.height = 1 + @max(self.height(slot.children[0]), self.height(slot.children[1]));
        assert(slot.height <= 32);
    }

    fn replace(self: *Generation, index: usize, replacement: ?usize) void {
        const parent = self.slots[index].parent;
        if (parent) |at| {
            const side: usize = @intFromBool(self.slots[at].children[1] == index);
            assert(self.slots[at].children[side] == index);
            self.slots[at].children[side] = replacement;
        } else {
            assert(self.waiting == index);
            self.waiting = replacement;
        }
        if (replacement) |at| self.slots[at].parent = parent;
    }

    fn rotate(self: *Generation, index: usize, side: u1) usize {
        const pivot = self.slots[index].children[side ^ 1].?;
        self.replace(index, pivot);
        self.slots[index].children[side ^ 1] = self.slots[pivot].children[side];
        if (self.slots[pivot].children[side]) |child| self.slots[child].parent = index;
        self.slots[pivot].children[side] = index;
        self.slots[index].parent = pivot;
        self.refresh(index);
        self.refresh(pivot);
        return pivot;
    }

    fn balance(self: *Generation, changed: ?usize) void {
        var current = changed;
        while (current) |index| {
            self.refresh(index);
            const children = self.slots[index].children;
            var root = index;
            if (self.height(children[0]) > self.height(children[1]) + 1) {
                const left = children[0].?;
                if (self.height(self.slots[left].children[1]) > self.height(self.slots[left].children[0])) _ = self.rotate(left, 0);
                root = self.rotate(index, 1);
            } else if (self.height(children[1]) > self.height(children[0]) + 1) {
                const right = children[1].?;
                if (self.height(self.slots[right].children[0]) > self.height(self.slots[right].children[1])) _ = self.rotate(right, 1);
                root = self.rotate(index, 0);
            }
            current = self.slots[root].parent;
        }
    }

    fn minimum(self: *const Generation, root: usize) usize {
        var index = root;
        while (self.slots[index].children[0]) |left| index = left;
        return index;
    }

    fn enqueue(self: *Generation, index: usize) void {
        const slot = &self.slots[index];
        assert(slot.state == .queued and self.waiting != index and slot.parent == null and slot.children[0] == null and slot.children[1] == null);
        var parent: ?usize = null;
        var current = self.waiting;
        var side: usize = 0;
        while (current) |at| {
            parent = at;
            side = @intFromBool(!ordered(slot, &self.slots[at]));
            current = self.slots[at].children[side];
        }
        slot.parent = parent;
        self.refresh(index);
        if (parent) |at| self.slots[at].children[side] = index else self.waiting = index;
        self.balance(parent);
    }

    fn dequeue(self: *Generation, index: usize) void {
        const slot = &self.slots[index];
        assert(slot.state == .queued);
        var changed = slot.parent;
        if (slot.children[0] == null or slot.children[1] == null) {
            self.replace(index, slot.children[@intFromBool(slot.children[0] == null)]);
        } else {
            const successor = self.minimum(slot.children[1].?);
            if (self.slots[successor].parent != index) {
                changed = self.slots[successor].parent;
                self.replace(successor, self.slots[successor].children[1]);
                self.slots[successor].children[1] = slot.children[1];
                self.slots[slot.children[1].?].parent = successor;
            } else changed = successor;
            self.replace(index, successor);
            self.slots[successor].children[0] = slot.children[0];
            self.slots[slot.children[0].?].parent = successor;
        }
        slot.children = .{ null, null };
        slot.parent = null;
        slot.height = 1;
        self.balance(changed);
    }

    fn ordered(a: *const Slot, b: *const Slot) bool {
        if (a.priority.urgency != b.priority.urgency) return @backingInt(a.priority.urgency) < @backingInt(b.priority.urgency);
        if (a.priority.player != b.priority.player) return a.priority.player < b.priority.player;
        if (a.priority.distance != b.priority.distance) return a.priority.distance < b.priority.distance;
        return a.sequence < b.sequence;
    }

    fn pick(self: *const Generation, required_only: bool) ?usize {
        const first = self.minimum(self.waiting orelse return null);
        const urgency = self.slots[first].priority.urgency;
        if (required_only and urgency != .required) return null;
        if (urgency == .required) return first;
        for ([_]bool{ true, false }) |after| {
            var selected: ?usize = null;
            for ([_]@FieldType(Priority, "urgency"){ .occupied, .streaming }) |kind| {
                var current = self.waiting;
                var candidate: ?usize = null;
                while (current) |index| {
                    const priority = self.slots[index].priority;
                    if (@backingInt(priority.urgency) < @backingInt(kind) or (priority.urgency == kind and after and priority.player <= self.last_player)) current = self.slots[index].children[1] else {
                        if (priority.urgency == kind) candidate = index;
                        current = self.slots[index].children[0];
                    }
                }
                if (candidate) |index| if (selected == null or self.slots[index].priority.player < self.slots[selected.?].priority.player) {
                    selected = index;
                };
            }
            if (selected) |index| {
                assert(self.slots[index].state == .queued);
                return index;
            }
        }
        unreachable;
    }

    fn releaseLocked(self: *Generation, index: usize) void {
        assert(self.slots[index].state != .free and self.slots[index].state != .running);
        if (self.slots[index].state == .ready) {
            self.remove(&self.finished, index);
            _ = self.ready_count.fetchSub(1, .release);
        }
        if (self.slots[index].state == .queued) {
            self.dequeue(index);
            self.queued_count -= 1;
        }
        self.unlinkOwner(index);
        self.slots[index].state = .free;
        self.free[self.free_count] = index;
        self.free_count += 1;
    }

    pub fn processOne(self: *Generation, io: std.Io) !bool {
        return try self.process(io, .{ .maximum = 1 }) != 0;
    }

    pub fn processBatch(self: *Generation, io: std.Io) !usize {
        return self.process(io, .{});
    }

    const Take = struct {
        required_only: bool = false,
        maximum: usize = batch_max,
        /// Nothing, if the queue is past this version.
        observed: ?u64 = null,
        /// Who takes, to be rung for the next section once there is nothing left.
        worker: ?*Worker = null,
    };

    /// Generates several sections, each taken as it is begun: those not begun stay queued, for
    /// whoever is free first. How many.
    fn process(self: *Generation, io: std.Io, how: Take) !usize {
        assert(how.maximum > 0 and how.maximum <= batch_max);
        var count: usize = 0;
        var generated: usize = 0;
        var timing: metrics.Span = .{};
        var cpu: metrics.Span = .{};
        defer {
            cpu.end();
            timing.end();
            if (generated != 0) self.generated.add(generated);
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (how.observed) |expected| if (self.completion_version != expected) return 0;
        if (how.worker) |worker| worker.idle = false;
        const allowance = self.work_limits.maximum(@max(self.owner_count, 1)) catch unreachable;
        const limit = @min(how.maximum, allowance.operations, allowance.bytes / section_bytes);
        while (count < limit) : (count += 1) {
            const index = self.pick(how.required_only) orelse {
                if (how.worker) |worker| worker.idle = true;
                break;
            };
            const slot = &self.slots[index];
            self.dequeue(index);
            slot.state = .running;
            self.queued_count -= 1;
            self.running_count += 1;
            self.last_player = slot.priority.player;
            var requests: [1]chunks.Source.Request = .{.{ .section = slot.section, .output = slot.destination, .token = index }};
            self.mutex.unlock(self.io);
            if (count == 0) {
                timing = self.duration.start();
                cpu = self.cpu.start();
            }
            self.source.?.readMany(io, .{ .requests = &requests, .owner = self });
            self.mutex.lockUncancelable(self.io);
            assert(requests[0].completed);
            if (requests[0].result) |_| {
                generated += 1;
            } else |err| if (err == error.Canceled) return err;
        }
        return count;
    }

    pub fn publish(self: *Generation, requests: []chunks.Source.Request) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var changed = false;
        for (requests) |*request| {
            if (request.completed) continue;
            request.completed = true;
            const index = request.token;
            const slot = &self.slots[index];
            assert(slot.state == .running);
            self.running_count -= 1;
            changed = true;
            if (slot.obsolete) {
                self.cancelLockedRunning(index);
                continue;
            }
            slot.result = request.result;
            slot.state = .ready;
            self.append(&self.finished, index);
            _ = self.ready_count.fetchAdd(1, .release);
            if (request.result) |length| {
                if (length > slot.destination.len or !chunks.encoding.valid(slot.destination[0..length])) {
                    slot.result = error.InvalidSection;
                } else {
                    const offset = chunks.encoding.blockOffset(slot.destination[0..length]);
                    if (slot.destination[offset] > 1) slot.result = error.InvalidSection;
                }
            } else |err| {
                assert(err != error.GenerationIncomplete);
                if (err == error.Canceled) {
                    self.remove(&self.finished, index);
                    slot.state = .queued;
                    self.enqueue(index);
                    self.queued_count += 1;
                    _ = self.ready_count.fetchSub(1, .release);
                    self.signalWork();
                }
            }
        }
        if (!changed) return;
        self.queued.set(self.slots.len - self.free_count);
        self.completion_version += 1;
        self.completion.broadcast(self.io);
        self.notify.set(self.io);
    }

    fn cancelLockedRunning(self: *Generation, index: usize) void {
        self.slots[index].state = .ready;
        self.append(&self.finished, index);
        self.slots[index].result = error.Obsolete;
        _ = self.ready_count.fetchAdd(1, .release);
    }

    pub fn version(self: *Generation) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.completion_version;
    }

    /// Until something is done that was not at version `expected`, helping meanwhile: what is
    /// required is generated here if no worker took it yet. With none of it queued or under way, what
    /// the waiter needs wants a slot that streaming sections hold, so those are generated.
    pub fn wait(self: *Generation, io: std.Io, expected: u64) !void {
        if (try self.process(io, .{ .required_only = true, .observed = expected }) != 0) return;
        while (true) {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.completion_version != expected or self.ready_count.load(.acquire) != 0) return;
                if (self.running_count != 0) {
                    self.completion.waitUncancelable(self.io, &self.mutex);
                    continue;
                }
                if (self.queued_count == 0) return error.GenerationStalled;
            }
            _ = try self.process(io, .{ .observed = expected });
        }
    }

    /// Has a worker rung for work until it unsubscribes.
    fn subscribe(self: *Generation, worker: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const place = for (&self.workers) |*place| {
            if (place.* == null) break place;
        } else unreachable;
        place.* = worker;
        worker.idle = true;
        self.signalWork();
    }

    fn unsubscribe(self: *Generation, worker: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.workers) |*place| if (place.* == worker) {
            place.* = null;
        };
        // What it was rung for is another's now.
        self.signalWork();
    }

    /// Rings an idle worker for each section queued. One that is busy looks again before it sleeps,
    /// so a section with nobody rung for it is taken by whoever is done first.
    fn signalWork(self: *Generation) void {
        var left = self.queued_count;
        for (self.workers) |place| {
            if (left == 0) return;
            const worker = place orelse continue;
            if (!worker.idle) continue;
            worker.idle = false;
            worker.bell.set(self.io);
            left -= 1;
        }
    }
};

/// Generates what is queued, as a part of a loop. Several share a queue, each on a thread of its own.
pub const Worker = struct {
    pub const count_max = 64;

    queue: *Generation,
    name: [15:0]u8 = @splat(0),
    bell: Bell = .{},
    /// Found nothing queued, and not rung since. The queue's, under its mutex.
    idle: bool = false,

    pub fn part(self: *Worker, index: usize) Part {
        _ = std.fmt.bufPrint(&self.name, "generation {d}", .{index}) catch unreachable;
        return .init(Worker, self, std.mem.sliceTo(&self.name, 0), &self.bell, .{ .begin = begin, .step = step, .end = end });
    }

    /// One of the queue's workers until it ends, after which the queue knows nothing of it.
    fn begin(self: *Worker) !void {
        self.queue.subscribe(self);
    }

    fn end(self: *Worker) void {
        self.queue.unsubscribe(self);
    }

    /// At rest, what is queued stays so, for when it goes on, or for whoever waits.
    fn step(self: *Worker, turn: Part.Turn) !Next {
        if (turn.resting) return .{ .rested = true };
        return .{ .worked = try self.queue.process(self.queue.io, .{ .worker = self }) != 0 };
    }
};

fn testSection(x: i32) chunks.Section {
    return .{ .world = 0, .x = x, .y = 0, .z = 0 };
}

test "a generated section is available while the next section is blocked" {
    const Source = struct {
        entered: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        fn read(self: *@This(), io: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests, 0..) |*request, index| {
                request.result = self.readOne(io, request.section, request.output);
                batch.complete(batch.requests[index..][0..1]);
            }
        }

        fn readOne(self: *@This(), io: std.Io, section: chunks.Section, destination: []u8) !usize {
            if (section.x == 1) {
                self.entered.set(io);
                self.proceed.waitUncancelable(io);
            }
            @memcpy(destination[0..3], &[_]u8{ 0, 7, 0 });
            return 3;
        }
    };
    const Reader = struct {
        queue: *Generation,
        result: anyerror!usize = 0,
        fn run(self: *@This()) void {
            self.result = self.queue.processBatch(std.testing.io);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var notified: Bell = .{};
    const queue = try Generation.init(arena.allocator(), std.testing.io, 2, &notified, &registry);
    var source: Source = .{};
    queue.setSource(chunks.Source.init(&source, Source.read));
    var destinations: [2][section_bytes]u8 = undefined;
    for (&destinations, 0..) |*destination, index| {
        try std.testing.expectEqual(@as(usize, 1), queue.submit(&.{.{ .section = testSection(@intCast(index)), .destination = destination, .token = index }}, .{}));
    }
    var worker: Reader = .{ .queue = queue };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&worker});
    {
        defer {
            source.proceed.set(std.testing.io);
            thread.join();
        }
        source.entered.waitUncancelable(std.testing.io);
        const first = queue.take(testSection(0)) orelse return error.CompletedSectionUnavailable;
        try std.testing.expectEqualSlices(u8, &.{ 0, 7, 0 }, try first.result);
        queue.release(first);
    }
    try std.testing.expectEqual(@as(usize, 2), try worker.result);
    const second = queue.take(testSection(1)).?;
    queue.release(second);
}

test "with no workers a waiter generates the streaming sections that hold every slot" {
    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests, 0..) |*request, index| {
                @memcpy(request.output[0..3], &[_]u8{ 0, 7, 0 });
                request.result = 3;
                batch.complete(batch.requests[index..][0..1]);
            }
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var notified: Bell = .{};
    const queue = try Generation.init(arena.allocator(), std.testing.io, 2, &notified, &registry);
    var source: Source = .{};
    queue.setSource(chunks.Source.init(&source, Source.read));
    var destinations: [3][section_bytes]u8 = undefined;
    for (destinations[0..2], 0..) |*destination, index| {
        try std.testing.expectEqual(@as(usize, 1), queue.submit(&.{.{ .section = testSection(@intCast(index)), .destination = destination, .token = index }}, .{}));
    }
    // Every slot is held, so a section the waiter requires finds none.
    const required: Generation.Request = .{ .section = testSection(2), .destination = &destinations[2], .token = 2 };
    try std.testing.expectEqual(@as(usize, 0), queue.submit(&.{required}, .{ .urgency = .required }));
    try queue.wait(std.testing.io, queue.version());
    for (0..2) |index| {
        const done = queue.take(testSection(@intCast(index))) orelse return error.SectionNotGenerated;
        try std.testing.expectEqualSlices(u8, &.{ 0, 7, 0 }, try done.result);
        queue.release(done);
    }
    try std.testing.expectEqual(@as(usize, 1), queue.submit(&.{required}, .{ .urgency = .required }));
}

/// Two sections at once, one to each worker, or one held until it is canceled.
const HeldSource = struct {
    entered: std.atomic.Value(usize) = .init(0),
    release: std.Io.Event = .unset,

    fn read(self: *HeldSource, io: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests, 0..) |*request, index| {
            _ = self.entered.fetchAdd(1, .acq_rel);
            self.release.waitUncancelable(io);
            request.result = chunks.uniform(@intCast(request.section.x), request.output);
            batch.complete(batch.requests[index..][0..1]);
        }
    }

    fn awaitEntered(self: *HeldSource, count: usize) !void {
        for (0..5000) |_| {
            if (self.entered.load(.acquire) >= count) return;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.NotGenerating;
    }
};

/// A queue with workers on threads of their own.
const Workers = struct {
    arena: std.heap.ArenaAllocator,
    registry: metrics.Registry,
    notified: Bell = .{},
    source: HeldSource = .{},
    queue: *Generation,
    workers: [2]Worker,
    parts: [2]Part,
    loops: storage.system.loop.Loops,

    fn open(self: *Workers, capacity: usize, count: usize) !void {
        const io = std.testing.io;
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        self.registry = try .init(std.testing.allocator, io, .{ .enabled = false });
        errdefer self.registry.deinit();
        self.notified = .{};
        self.source = .{};
        self.queue = try .init(self.arena.allocator(), io, capacity, &self.notified, &self.registry);
        self.queue.setSource(chunks.Source.init(&self.source, HeldSource.read));
        for (self.workers[0..count], self.parts[0..count], 0..) |*worker, *part, index| {
            worker.* = .{ .queue = self.queue };
            part.* = worker.part(index);
        }
        self.loops = .{ .io = io, .parts = self.parts[0..count] };
        try self.loops.start();
    }

    fn close(self: *Workers) void {
        self.source.release.set(std.testing.io);
        self.loops.rest(null) catch {};
        self.registry.deinit();
        self.arena.deinit();
    }

    fn awaitReady(self: *Workers, count: usize) !void {
        for (0..5000) |_| {
            if (self.queue.ready_count.load(.acquire) == count) return;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.NotGenerated;
    }
};

/// Two workers stepped by hand, and what comes while the first section of a round is generated.
const Stepped = struct {
    queue: *Generation,
    workers: [2]Worker,
    /// Who generates, set by whoever steps it.
    busy: [2]bool = @splat(false),
    generated: [2]usize = @splat(0),
    current: usize = 0,
    buffers: [2][section_bytes]u8 = undefined,
    /// The other worker begins only once the first is busy.
    late: bool = false,
    arrives: bool = false,
    outcome: anyerror!void = error.NotGenerated,

    /// A turn of a loop with this worker alone: stepped if it was rung, until it finds nothing.
    fn turn(self: *Stepped, worker: usize) !void {
        if (!self.workers[worker].bell.hear()) return;
        const before = self.current;
        defer self.current = before;
        self.current = worker;
        self.busy[worker] = true;
        defer self.busy[worker] = false;
        while ((try self.workers[worker].step(.{ .rung = true, .resting = false })).worked) {}
    }

    fn submit(self: *Stepped, x: usize) !void {
        try std.testing.expectEqual(1, self.queue.submit(&.{.{ .section = testSection(@intCast(x)), .destination = &self.buffers[x], .token = x }}, .{}));
    }

    fn read(self: *Stepped, _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests, 0..) |*request, index| {
            self.generated[self.current] += 1;
            if (request.section.x == 0) self.outcome = self.meanwhile();
            request.result = chunks.uniform(7, request.output);
            batch.complete(batch.requests[index..][0..1]);
        }
    }

    /// One worker is busy for as long as this takes, and the other sleeps.
    fn meanwhile(self: *Stepped) !void {
        const other = 1 - self.current;
        assert(!self.busy[other]);
        if (self.late) try self.workers[other].begin();
        if (self.arrives) try self.submit(1);
        try self.turn(other);
        if (self.generated[other] != 1) return error.SectionWaitedForABusyWorker;
    }
};

test "no section waits in line while a worker sleeps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var notified: Bell = .{};
    // One comes while a worker is busy, whichever was rung last, and both are there before the
    // second worker is.
    for ([_]bool{ false, true }) |late| {
        const queue = try Generation.init(arena.allocator(), std.testing.io, 2, &notified, &registry);
        var stepped: Stepped = .{ .queue = queue, .workers = @splat(.{ .queue = queue }), .late = late, .arrives = !late };
        queue.setSource(chunks.Source.init(&stepped, Stepped.read));
        try stepped.workers[0].begin();
        if (!late) try stepped.workers[1].begin();
        for (0..if (late) 1 else Worker.count_max + 1) |_| {
            stepped.generated = @splat(0);
            try stepped.submit(0);
            if (late) try stepped.submit(1);
            for (0..2) |worker| try stepped.turn(worker);
            try stepped.outcome;
            for (0..2) |x| queue.release(queue.take(testSection(@intCast(x))) orelse return error.NotGenerated);
        }
        for (&stepped.workers) |*worker| worker.end();
    }
}

test "a worker that ends leaves what it was rung for to one that sleeps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var notified: Bell = .{};
    const queue = try Generation.init(arena.allocator(), std.testing.io, 1, &notified, &registry);
    var workers: [2]Worker = @splat(.{ .queue = queue });
    for (&workers) |*worker| try worker.begin();
    var destination: [section_bytes]u8 = undefined;
    try std.testing.expectEqual(1, queue.submit(&.{.{ .section = testSection(0), .destination = &destination, .token = 0 }}, .{}));
    const rung: usize = @intFromBool(workers[1].bell.isSet());
    try std.testing.expect(workers[rung].bell.isSet() and !workers[1 - rung].bell.isSet());
    workers[rung].end();
    try std.testing.expect(workers[1 - rung].bell.isSet());
    workers[1 - rung].end();
}

test "workers generate at once, and what they made is kept as they stop and go on" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var running: Workers = undefined;
    try running.open(4, 2);
    defer running.close();
    const queue = running.queue;
    var buffers: [2][section_bytes]u8 = undefined;
    try std.testing.expectEqual(2, queue.submit(&.{
        .{ .section = testSection(1), .destination = &buffers[0], .token = 0 },
        .{ .section = testSection(2), .destination = &buffers[1], .token = 1 },
    }, .{}));
    try running.source.awaitEntered(2);
    running.source.release.set(std.testing.io);
    try running.awaitReady(2);
    try running.loops.rest(null);
    try running.loops.start();
    for (1..3) |x| {
        const result = queue.take(testSection(@intCast(x))).?;
        try std.testing.expectEqual(@as(u16, @intCast(x)), std.mem.readInt(u16, (try result.result)[1..3], .little));
        queue.release(result);
    }
    try std.testing.expectEqual(queue.slots.len, queue.free_count);
}

test "a section canceled while it is generated keeps its destination until it is done" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var running: Workers = undefined;
    try running.open(1, 1);
    defer running.close();
    const queue = running.queue;
    var destination: [section_bytes]u8 = undefined;
    try std.testing.expectEqual(1, queue.submit(&.{.{ .section = testSection(0), .destination = &destination, .token = 42 }}, .{}));
    try running.source.awaitEntered(1);
    queue.update(0, null);
    try std.testing.expect(queue.next() == null);
    try std.testing.expectEqual(0, queue.free_count);
    running.source.release.set(std.testing.io);
    try running.awaitReady(1);
    const completion = queue.next().?;
    try std.testing.expectEqual(42, completion.token);
    try std.testing.expectError(error.Obsolete, completion.result);
    queue.release(completion);
    try std.testing.expectEqual(1, queue.free_count);
}
