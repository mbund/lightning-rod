//! A fuzzer's program: the registry explorer and the package's own, if it has one, over the seeds
//! asked for, in the mode asked for. Or one input the coverage guided target chose, replayed from
//! its file as the target ran it: a crash Zig's fuzzer kept.
//!
//!   --seeds=FIRST-LAST  --mode=replay|crash|sweep|power  --ticks=N
//!   --bytes=FILE

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const package = @import("explorer");

pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) !void {
    var options: fuzz.Options = .{};
    var bytes: ?[]const u8 = null;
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
        } else if (std.mem.startsWith(u8, argument, "--bytes=")) {
            bytes = argument[8..];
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
    if (bytes) |path| {
        // As the target's Smith fills its input from a file: what is past the input's size left
        // out, what is short of it zeros.
        const file = try std.Io.Dir.cwd().readFileAlloc(init.io, path, std.heap.page_allocator, .unlimited);
        defer std.heap.page_allocator.free(file);
        const input = try std.heap.page_allocator.create([fuzz.harness.input_bytes]u8);
        defer std.heap.page_allocator.destroy(input);
        input.* = @splat(0);
        const taken = @min(file.len, input.len);
        @memcpy(input[0..taken], file[0..taken]);
        if (!try fuzz.runBytes(std.heap.page_allocator, init.io, input, explorers[0..count], &output.interface)) return error.RunsPart;
        return;
    }
    if (!try fuzz.run(std.heap.page_allocator, init.io, options, explorers[0..count], &output.interface)) return error.RunsPart;
}
