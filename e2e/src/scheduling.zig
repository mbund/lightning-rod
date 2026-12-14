const std = @import("std");

pub const priority = 1;

pub fn enable() !void {
    const result = std.os.linux.sched_setscheduler(0, .{ .mode = .FIFO }, &.{ .priority = priority });
    switch (std.os.linux.errno(result)) {
        .SUCCESS => {},
        .PERM => return error.RealtimePermissionRequired,
        else => return error.SchedulerConfigurationFailed,
    }
}

pub fn preflight() !void {
    var limit: std.os.linux.rlimit = undefined;
    if (std.os.linux.errno(std.os.linux.getrlimit(.RTPRIO, &limit)) != .SUCCESS) return error.SchedulerConfigurationFailed;
    if (limit.cur < priority and limit.max >= priority) {
        limit.cur = priority;
        if (std.os.linux.errno(std.os.linux.setrlimit(.RTPRIO, &limit)) != .SUCCESS) return error.SchedulerConfigurationFailed;
    }
    const previous = std.os.linux.sched_getscheduler(0);
    if (std.os.linux.errno(previous) != .SUCCESS) return error.SchedulerConfigurationFailed;
    var parameter: std.os.linux.sched_param = undefined;
    if (std.os.linux.errno(std.os.linux.sched_getparam(0, &parameter)) != .SUCCESS) return error.SchedulerConfigurationFailed;
    try enable();
    if (std.os.linux.errno(std.os.linux.sched_setscheduler(0, @bitCast(@as(i32, @intCast(previous))), &parameter)) != .SUCCESS)
        return error.SchedulerRestoreFailed;
}
