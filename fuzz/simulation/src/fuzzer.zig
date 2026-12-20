//! A fuzzer's program: the registry explorer and the package's own, if it has one, over the seeds
//! asked for, in the mode asked for.
//!
//!   --seeds=FIRST-LAST  --mode=replay|crash|sweep|power  --ticks=N

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const package = @import("explorer");

pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) !void {
    var options: fuzz.Options = .{};
    var args = init.minimal.args.iterate();
    _ = args.skip();
    while (args.next()) |argument| {
        if (std.mem.startsWith(u8, argument, "--seeds=")) {
            const seeds = argument[8..];
            const dash = std.mem.indexOfScalar(u8, seeds, '-');
            const first = try std.fmt.parseInt(u64, seeds[0 .. dash orelse seeds.len], 10);
            options.seeds = .{ first, if (dash) |at| try std.fmt.parseInt(u64, seeds[at + 1 ..], 10) else first };
        } else if (std.mem.startsWith(u8, argument, "--mode=")) {
            options.mode = std.meta.stringToEnum(fuzz.harness.Mode, argument[7..]) orelse return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, argument, "--ticks=")) {
            options.ticks = try std.fmt.parseInt(usize, argument[8..], 10);
        } else return error.InvalidArgument;
    }
    var explorers: [2]fuzz.Explorer = undefined;
    explorers[0] = fuzz.registry.create();
    var count: usize = 1;
    if (package.create()) |own| {
        explorers[count] = own;
        count += 1;
    }
    const output_buffer = try std.heap.page_allocator.alloc(u8, 4096);
    defer std.heap.page_allocator.free(output_buffer);
    var output = std.Io.File.stdout().writer(init.io, output_buffer);
    defer output.interface.flush() catch {};
    if (!try fuzz.run(std.heap.page_allocator, init.io, options, explorers[0..count], &output.interface)) return error.RunsPart;
}
