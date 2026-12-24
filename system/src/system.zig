pub const FileBatch = @import("file_io.zig").FileBatch;
pub const Memory = @import("memory.zig").Memory;
pub const work = @import("work.zig");
pub const waits = @import("waits.zig");
pub const BatchIndex = @import("batch_index.zig").BatchIndex;
pub const IndexSet = @import("index_set.zig").IndexSet;
/// Room a bound sizes, written only up to a high-water mark as it is used.
pub const Reserved = @import("reserved.zig").Reserved;
pub const ReservedAligned = @import("reserved.zig").ReservedAligned;
pub const bit_sets = @import("bit_sets.zig");
/// The loop every server runs, its parts, their bells and the queues between them.
pub const loop = @import("loop.zig");
pub const Pages = @import("pages.zig").Pages;
pub const Sorted = @import("sorted.zig").Sorted;
pub const Lookup = @import("lookup.zig").Lookup;
pub const HashIndex = @import("hash_index.zig").HashIndex;
const cursor_list = @import("cursor_list.zig");
pub const CursorList = cursor_list.CursorList;
pub const Cursor = cursor_list.Cursor;
pub const BuddyAllocator = @import("buddy_allocator.zig").BuddyAllocator;
/// A std.Io for tests, with virtual time and seeded randomness.
pub const DeterministicIo = @import("deterministic_io.zig").DeterministicIo;
/// The in-memory disk of a DeterministicIo, whose power a test can cut.
pub const SimulatedDisk = @import("simulated_disk.zig").SimulatedDisk;
/// What a fuzzer draws of its disk's faults, none for a plain test.
pub const DiskFaults = @import("disk_faults.zig").DiskFaults;
/// The id of the boot the machine is in, read through the Io.
pub const boot = @import("boot.zig");
/// What the machine lets the process use, read through the Io.
pub const machine = @import("machine.zig");
/// Seeded models of a subject against a reference, run from seeds or fuzzer bytes.
pub const model = @import("model.zig");

test {
    _ = @import("work.zig");
    _ = @import("waits.zig");
    _ = @import("loop.zig");
    _ = @import("batch_index.zig");
    _ = @import("pages.zig");
    _ = @import("sorted.zig");
    _ = @import("lookup.zig");
    _ = @import("hash_index.zig");
    _ = @import("cursor_list.zig");
    _ = @import("buddy_allocator.zig");
    _ = @import("deterministic_io.zig");
    _ = @import("simulated_disk.zig");
    _ = @import("simulated_disk_test.zig");
    _ = @import("disk_faults.zig");
    _ = @import("boot.zig");
    _ = @import("machine.zig");
    _ = @import("model.zig");
    _ = @import("index_set.zig");
    _ = @import("reserved.zig");
    _ = @import("bit_sets.zig");
    _ = @import("file_io.zig");
}
