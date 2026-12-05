//
// The config file's path on every platform, and the failure when a variable its rule needs is missing.
//

const std = @import("std");
const config_state = @import("config_state");
const config_path = config_state.config_path;
const platform_lib = config_state.platform;
const utils = @import("utils");

const names: platform_lib.AppNames = .{
    .name = "ziggy-app",
    .title = "Ziggy App",
};

test "config path: linux takes XDG_CONFIG_HOME when it is set" {
    const allocator = std.testing.allocator;

    const found = try config_path.path(allocator, .linux, names, .{
        .home = "/home/ash",
        .xdg_config_home = "/home/ash/settings",
    }, "");
    defer allocator.free(found);
    try std.testing.expectEqualStrings("/home/ash/settings/ziggy-app/config.toml", found);
}

test "config path: linux falls back to the home directory when XDG_CONFIG_HOME is empty" {
    const allocator = std.testing.allocator;

    const found = try config_path.path(allocator, .linux, names, .{
        .home = "/home/ash",
        .xdg_config_home = "",
    }, "");
    defer allocator.free(found);
    try std.testing.expectEqualStrings("/home/ash/.config/ziggy-app/config.toml", found);
}

test "config path: macos takes CFFIXED_USER_HOME before HOME" {
    const allocator = std.testing.allocator;

    const found = try config_path.path(allocator, .macos, names, .{
        .home = "/Users/ash",
        .cf_fixed_user_home = "/Users/fixed",
    }, "");
    defer allocator.free(found);
    try std.testing.expectEqualStrings("/Users/fixed/.config/ziggy-app/config.toml", found);
}

test "config path: windows uses the app's title" {
    const allocator = std.testing.allocator;

    const found = try config_path.path(allocator, .windows, names, .{
        .app_data = "C:\\Users\\ash\\AppData\\Roaming",
    }, "");
    defer allocator.free(found);
    try std.testing.expectEqualStrings("C:\\Users\\ash\\AppData\\Roaming\\Ziggy App\\config.toml", found);
}

test "config path: the override wins on every platform and needs no other variable" {
    const allocator = std.testing.allocator;

    for ([_]platform_lib.Platform{ .linux, .macos, .windows }) |platform| {
        const found = try config_path.path(allocator, platform, names, .{
            .config_dir_override = "/chosen/config",
        }, "");
        defer allocator.free(found);
        if (platform == .windows) {
            try std.testing.expectEqualStrings("/chosen/config\\config.toml", found);
        }
        else {
            try std.testing.expectEqualStrings("/chosen/config/config.toml", found);
        }
    }
}

test "config path: a mobile keeps the file in the app's data directory" {
    const allocator = std.testing.allocator;

    for ([_]platform_lib.Platform{ .android, .ios }) |platform| {
        const found = try config_path.path(allocator, platform, names, .{}, "/data/app/files");
        defer allocator.free(found);
        try std.testing.expectEqualStrings("/data/app/files/config.toml", found);
    }
}

test "config path: each missing variable fails naming it" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.Thrown, config_path.path(allocator, .linux, names, .{}, ""));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "XDG_CONFIG_HOME") != null);

    try std.testing.expectError(error.Thrown, config_path.path(allocator, .windows, names, .{}, ""));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "APPDATA") != null);

    try std.testing.expectError(error.Thrown, config_path.path(allocator, .macos, names, .{}, ""));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "CFFIXED_USER_HOME") != null);
}
