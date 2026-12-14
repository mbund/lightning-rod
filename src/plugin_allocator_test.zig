const std = @import("std");
const PluginAllocator = @import("plugin_allocator.zig").PluginAllocator;

test "plugin allocations preserve alignment ownership and the reservation limit" {
    var permanent = PluginAllocator.init(std.testing.allocator, 1024);
    defer permanent.deinit();
    var assigned: [2]u64 = undefined;
    try permanent.trackPlugins(&assigned);
    permanent.beginPlugin(0);
    const first = try permanent.allocator().alignedAlloc(u8, .fromByteUnits(128), 128);
    @memset(first, 11);
    try std.testing.expect(@intFromPtr(first.ptr) % 128 == 0);
    try std.testing.expect(permanent.ownsCurrentPluginAllocation(first.ptr));
    try std.testing.expectError(error.OutOfMemory, permanent.allocator().alloc(u8, 1024));
    permanent.endPlugin();
    permanent.beginPlugin(1);
    const second = try permanent.allocator().create(u64);
    second.* = 22;
    try std.testing.expect(!permanent.ownsCurrentPluginAllocation(first.ptr));
    try std.testing.expect(permanent.ownsCurrentPluginAllocation(second));
    var foreign: u64 = 0;
    try std.testing.expect(!permanent.ownsCurrentPluginAllocation(&foreign));
    permanent.endPlugin();
    try std.testing.expect(permanent.used() > assigned[0] + assigned[1]);
    permanent.seal();
    try std.testing.expectEqual(@as(u8, 11), first[0]);
    try std.testing.expectEqual(@as(u64, 22), second.*);
}
