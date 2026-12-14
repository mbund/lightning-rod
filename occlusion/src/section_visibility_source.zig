const std = @import("std");
const visibility = @import("section_visibility.zig");
const assert = std.debug.assert;

pub const Components = struct {
    reached: [27][64]u64 = undefined,
    incoming: [27][64]u64 = undefined,
    touched: u27 = 0,
    cells: u27 = 0,
    faces: [27]u6 = @splat(0),
    visits: usize = 0,

    fn touch(self: *Components, index: usize) void {
        const bit = @as(u27, 1) << @intCast(index);
        if (self.touched & bit != 0) return;
        self.touched |= bit;
        self.reached[index] = @splat(0);
        self.incoming[index] = @splat(0);
    }

    pub fn solve(self: *Components, materials: *const [27]*const visibility.Section, voxel: u12, margin: usize, workspace: *visibility.Workspace) void {
        assert(margin > 0 and margin <= 16);
        self.touched = 0;
        self.cells = 0;
        self.faces = @splat(0);
        self.visits = 0;
        self.touch(13);
        self.incoming[13][voxel / 64] = @as(u64, 1) << @intCast(voxel % 64);
        var pending: u27 = 1 << 13;
        while (pending != 0) {
            const cell = @ctz(pending);
            pending &= pending - 1;
            const coordinates = [_]usize{ cell % 3, cell / 3 % 3, cell / 9 };
            const first = [_]usize{ if (coordinates[0] == 0) 16 - margin else 0, if (coordinates[1] == 0) 16 - margin else 0, if (coordinates[2] == 0) 16 - margin else 0 };
            const last = [_]usize{ if (coordinates[0] == 2) margin else 16, if (coordinates[1] == 2) margin else 16, if (coordinates[2] == 2) margin else 16 };
            const x_mask = (((@as(u64, 1) << @intCast(last[0] - first[0])) - 1) << @intCast(first[0]));
            var permitted: [64]u64 = @splat(0);
            for (first[1]..last[1]) |y| {
                for (first[2]..last[2]) |z| permitted[y * 4 + z / 4] |= x_mask << @intCast(z % 4 * 16);
            }
            const before = self.reached[cell];
            const faces = materials[cell].expandComponents(&self.incoming[cell], &permitted, &self.reached[cell], workspace);
            const added: [64]u64 = @as(@Vector(64, u64), self.reached[cell]) & ~@as(@Vector(64, u64), before);
            if (@reduce(.Or, @as(@Vector(64, u64), added)) == 0) continue;
            self.faces[cell] |= faces;
            self.cells |= @as(u27, 1) << cell;
            self.visits += 1;
            for (0..6) |face| {
                const axis = face / 2;
                const positive = face & 1 != 0;
                if ((positive and coordinates[axis] == 2) or (!positive and coordinates[axis] == 0)) continue;
                const stride = [_]usize{ 1, 3, 9 };
                const next = if (positive) cell + stride[axis] else cell - stride[axis];
                if (materials[next].kind == .solid) continue;
                self.touch(next);
                if (visibility.transportFace(&added, face, &self.incoming[next])) pending |= @as(u27, 1) << @intCast(next);
            }
        }
    }
};
