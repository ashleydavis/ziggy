//
// Gives a test's core directories of its own, so no test reads or writes the developer's own files.
//

const std = @import("std");
const ziggy = @import("ziggy");

//
// An environment of the test's own, set as the process environment, with the app's config and state directories under the test's
// temporary directory.
//
pub const TestEnvironment = struct {
    // The environment the core reads.
    map: std.process.Environ.Map,
};

//
// Makes the test's environment and sets it as the process environment. The caller frees it with freeTestEnvironment.
//
pub fn useTestEnvironment(allocator: std.mem.Allocator, tmp_dir: std.testing.TmpDir) !*TestEnvironment {
    const environment = try allocator.create(TestEnvironment);
    errdefer allocator.destroy(environment);
    environment.map = try std.testing.environ.createMap(allocator);
    errdefer environment.map.deinit();

    const directory_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(directory_path);

    const config_path = try std.fs.path.join(allocator, &.{ directory_path, "config" });
    defer allocator.free(config_path);
    const config_name = try ziggy.config_state.platform.appVariableName(allocator, "ziggy-template", "_CONFIG_DIR");
    defer allocator.free(config_name);
    try environment.map.put(config_name, config_path);

    const state_path = try std.fs.path.join(allocator, &.{ directory_path, "state" });
    defer allocator.free(state_path);
    const state_name = try ziggy.config_state.platform.appVariableName(allocator, "ziggy-template", "_STATE_DIR");
    defer allocator.free(state_name);
    try environment.map.put(state_name, state_path);

    ziggy.utils.process_env.setEnvironMap(&environment.map);
    return environment;
}

//
// Clears the process environment and frees the test's environment.
//
pub fn freeTestEnvironment(allocator: std.mem.Allocator, environment: *TestEnvironment) void {
    ziggy.utils.process_env.setEnvironMap(null);
    environment.map.deinit();
    allocator.destroy(environment);
}
