//
// Tests of the core's calls to the native app: the theme, key press and new-window calls' text and the fields they need.
//

const std = @import("std");
const ziggy = @import("ziggy");

const native_message = ziggy.native_message;

test "a theme call encodes to the setting, the theme and the background" {
    const text = try native_message.encode(std.testing.allocator, .{
        .theme = .{
            .setting = "system",
            .theme = "dark",
            .background = "#000000",
        },
    }, null);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\"type\":\"theme\",\"setting\":\"system\",\"theme\":\"dark\",\"background\":\"#000000\"}", text);
}

test "a theme call parses back to the same three fields" {
    const call = try native_message.parse(std.testing.allocator, "{\"type\":\"theme\",\"setting\":\"light\",\"theme\":\"light\",\"background\":\"#ffffff\"}");
    defer native_message.freeCall(std.testing.allocator, call);
    try std.testing.expectEqual(native_message.Call.theme, std.meta.activeTag(call));
    try std.testing.expectEqualStrings("light", call.theme.setting);
    try std.testing.expectEqualStrings("light", call.theme.theme);
    try std.testing.expectEqualStrings("#ffffff", call.theme.background);
}

test "a key press call encodes to its key" {
    const text = try native_message.encode(std.testing.allocator, .{
        .key_press = "CmdOrCtrl+Plus",
    }, null);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\"type\":\"key-press\",\"key\":\"CmdOrCtrl+Plus\"}", text);
}

test "a key press call parses back to the same key" {
    const call = try native_message.parse(std.testing.allocator, "{\"type\":\"key-press\",\"key\":\"Escape\"}");
    defer native_message.freeCall(std.testing.allocator, call);
    try std.testing.expectEqual(native_message.Call.key_press, std.meta.activeTag(call));
    try std.testing.expectEqualStrings("Escape", call.key_press);
}

test "a key press call with no key is InvalidCall" {
    try std.testing.expectError(error.InvalidCall, native_message.parse(std.testing.allocator, "{\"type\":\"key-press\"}"));
}

test "a theme call missing any field is InvalidCall" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidCall, native_message.parse(allocator, "{\"type\":\"theme\",\"setting\":\"light\",\"theme\":\"light\"}"));
    try std.testing.expectError(error.InvalidCall, native_message.parse(allocator, "{\"type\":\"theme\",\"setting\":\"light\",\"background\":\"#ffffff\"}"));
    try std.testing.expectError(error.InvalidCall, native_message.parse(allocator, "{\"type\":\"theme\",\"theme\":\"light\",\"background\":\"#ffffff\"}"));
}

test "a new-window call encodes its arguments in order and parses back to the same arguments" {
    const text = try native_message.encode(std.testing.allocator, .{
        .new_window = &.{ "-geometry=640x480", "--profile", "two" },
    }, null);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\"type\":\"new-window\",\"arguments\":[\"-geometry=640x480\",\"--profile\",\"two\"]}", text);
    const call = try native_message.parse(std.testing.allocator, text);
    defer native_message.freeCall(std.testing.allocator, call);
    try std.testing.expectEqual(native_message.Call.new_window, std.meta.activeTag(call));
    try std.testing.expectEqual(@as(usize, 3), call.new_window.len);
    try std.testing.expectEqualStrings("-geometry=640x480", call.new_window[0]);
    try std.testing.expectEqualStrings("--profile", call.new_window[1]);
    try std.testing.expectEqualStrings("two", call.new_window[2]);
}

test "an empty new-window argument list round-trips" {
    const text = try native_message.encode(std.testing.allocator, .{
        .new_window = &.{},
    }, null);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\"type\":\"new-window\",\"arguments\":[]}", text);
    const call = try native_message.parse(std.testing.allocator, text);
    defer native_message.freeCall(std.testing.allocator, call);
    try std.testing.expectEqual(native_message.Call.new_window, std.meta.activeTag(call));
    try std.testing.expectEqual(@as(usize, 0), call.new_window.len);
}

test "a new-window call without arguments is InvalidCall" {
    try std.testing.expectError(error.InvalidCall, native_message.parse(std.testing.allocator, "{\"type\":\"new-window\"}"));
}

test "a splash-fading call encodes to the fade's duration and parses back to it" {
    const text = try native_message.encode(std.testing.allocator, .{
        .splash_fading = 2000,
    }, null);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\"type\":\"splash-fading\",\"durationMilliseconds\":2000}", text);
    const call = try native_message.parse(std.testing.allocator, text);
    try std.testing.expectEqual(@as(u32, 2000), call.splash_fading);
}

test "a splash-fading call with no duration is not a call" {
    try std.testing.expectError(error.InvalidCall, native_message.parse(std.testing.allocator, "{\"type\":\"splash-fading\"}"));
}
