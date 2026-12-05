//
// Reading a process environment variable from the thread's environment, or from the operating system when the thread has none.
//

const std = @import("std");
const utils = @import("utils");

//
// The value of the named variable, copied with the allocator and freed by the caller, or null when it is not set. A thread whose environment was set with
// utils.process_env (a test, or the core's main thread) is read from there; a native app's thread, which has none, reads the
// operating system's own environment.
//
pub fn get(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
    if (utils.process_env.getEnvironMap()) |map| {
        const value = map.get(name) orelse return null;
        return try allocator.dupe(u8, value);
    }
    const name_z = try allocator.dupeZ(u8, name);
    defer allocator.free(name_z);
    const value = std.c.getenv(name_z.ptr) orelse return null;
    return try allocator.dupe(u8, std.mem.span(value));
}
