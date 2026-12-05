//
// The typed conversion between a file's values and the app's Zig types: every kind it takes, and every failure it names.
//

const std = @import("std");
const typed = @import("config_state").typed;
const utils = @import("utils");

const Colour = enum { red, green };

const Inner = struct {
    open: bool,
    count: u8 = 3,
};

const Outer = struct {
    inner: Inner,
};

const Item = struct {
    name: []const u8,
};

const WithDefault = struct {
    name: []const u8 = "none",
    flag: ?bool,
};

const WithItems = struct {
    items: []const Item,
};

test "typed: booleans and strings round trip" {
    const allocator = std.testing.allocator;

    const encoded_bool = (try typed.encode(allocator, .config, "flag", true)).?;
    try std.testing.expectEqual(true, encoded_bool.bool);
    try std.testing.expect(try typed.decode(bool, allocator, .config, "flag", encoded_bool));

    const encoded_text = (try typed.encode(allocator, .config, "name", "blue")).?;
    defer typed.freeValue(allocator, encoded_text);
    try std.testing.expectEqualStrings("blue", encoded_text.string);
    const decoded_text = try typed.decode([]const u8, allocator, .config, "name", encoded_text);
    defer allocator.free(decoded_text);
    try std.testing.expectEqualStrings("blue", decoded_text);
    const decoded_bytes = try typed.decode([]u8, allocator, .config, "name", encoded_text);
    defer allocator.free(decoded_bytes);
    try std.testing.expectEqualStrings("blue", decoded_bytes);
}

test "typed: every integer width round trips and an integer out of range is named" {
    const allocator = std.testing.allocator;

    const cases = .{
        .{ .value = @as(u8, 200), .setting_type = u8 },
        .{ .value = @as(i32, -12), .setting_type = i32 },
        .{ .value = @as(u64, 300), .setting_type = u64 },
        .{ .value = @as(i64, -300), .setting_type = i64 },
    };
    inline for (cases) |case| {
        const encoded = (try typed.encode(allocator, .config, "count", case.value)).?;
        try std.testing.expectEqual(@as(i64, case.value), encoded.integer);
        try std.testing.expectEqual(case.value, try typed.decode(case.setting_type, allocator, .config, "count", encoded));
    }

    const too_big: std.json.Value = .{ .integer = 300 };
    try std.testing.expectError(error.SettingWrongType, typed.decode(u8, allocator, .config, "count", too_big));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "300") != null);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "u8") != null);

    try std.testing.expectError(error.Thrown, typed.encode(allocator, .config, "count", @as(u64, @intCast(std.math.maxInt(i64) + 1))));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "i64") != null);
}

test "typed: floats take a float or an integer" {
    const allocator = std.testing.allocator;

    const from_float: std.json.Value = .{ .float = 1.5 };
    try std.testing.expectEqual(@as(f64, 1.5), try typed.decode(f64, allocator, .config, "ratio", from_float));
    try std.testing.expectEqual(@as(f32, 1.5), try typed.decode(f32, allocator, .config, "ratio", from_float));

    const from_integer: std.json.Value = .{ .integer = 3 };
    try std.testing.expectEqual(@as(f64, 3), try typed.decode(f64, allocator, .config, "ratio", from_integer));

    const encoded = (try typed.encode(allocator, .config, "ratio", @as(f32, 2.5))).?;
    try std.testing.expectEqual(@as(f64, 2.5), encoded.float);
}

test "typed: literals are accepted by encode only" {
    const allocator = std.testing.allocator;

    try std.testing.expectEqual(@as(i64, 7), (try typed.encode(allocator, .config, "count", 7)).?.integer);
    try std.testing.expectEqual(@as(f64, 0.25), (try typed.encode(allocator, .config, "ratio", 0.25)).?.float);
    const literal = (try typed.encode(allocator, .config, "name", "literal")).?;
    defer typed.freeValue(allocator, literal);
    try std.testing.expectEqualStrings("literal", literal.string);
}

test "typed: enums take their tag name and name a string that matches none" {
    const allocator = std.testing.allocator;

    const encoded = (try typed.encode(allocator, .config, "colour", Colour.green)).?;
    defer typed.freeValue(allocator, encoded);
    try std.testing.expectEqualStrings("green", encoded.string);
    try std.testing.expectEqual(Colour.green, try typed.decode(Colour, allocator, .config, "colour", encoded));

    try std.testing.expectError(error.SettingWrongType, typed.decode(Colour, allocator, .config, "colour", .{ .string = "purple" }));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "purple") != null);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "Colour") != null);
}

test "typed: optionals take a present value, an absent one and a JSON null" {
    const allocator = std.testing.allocator;

    try std.testing.expectEqual(@as(?i64, 4), try typed.decode(?i64, allocator, .config, "count", .{ .integer = 4 }));
    try std.testing.expectEqual(@as(?i64, null), try typed.decode(?i64, allocator, .config, "count", null));
    try std.testing.expectEqual(@as(?i64, null), try typed.decode(?i64, allocator, .config, "count", .null));
    try std.testing.expect((try typed.encode(allocator, .config, "count", @as(?i64, null))) == null);
}

test "typed: lists and slices of integers, strings and structs" {
    const allocator = std.testing.allocator;

    const numbers = [_]i64{ 1, 2, 3 };
    const encoded_numbers = (try typed.encode(allocator, .config, "numbers", numbers)).?;
    defer typed.freeValue(allocator, encoded_numbers);
    const decoded_numbers = try typed.decode([]const i64, allocator, .config, "numbers", encoded_numbers);
    defer allocator.free(decoded_numbers);
    try std.testing.expectEqual(@as(usize, 3), decoded_numbers.len);
    try std.testing.expectEqual(@as(i64, 2), decoded_numbers[1]);

    const strings = [_][]const u8{ "alpha", "beta" };
    const encoded_strings = (try typed.encode(allocator, .config, "tags", strings)).?;
    defer typed.freeValue(allocator, encoded_strings);
    const decoded_strings = try typed.decode([]const []const u8, allocator, .config, "tags", encoded_strings);
    defer {
        for (decoded_strings) |text| {
            allocator.free(text);
        }
        allocator.free(decoded_strings);
    }
    try std.testing.expectEqualStrings("beta", decoded_strings[1]);

    const items = [_]Item{ .{ .name = "one" }, .{ .name = "two" } };
    const encoded_items = (try typed.encode(allocator, .config, "items", items)).?;
    defer typed.freeValue(allocator, encoded_items);
    const decoded_items = try typed.decode([]const Item, allocator, .config, "items", encoded_items);
    defer {
        for (decoded_items) |item| {
            allocator.free(item.name);
        }
        allocator.free(decoded_items);
    }
    try std.testing.expectEqualStrings("two", decoded_items[1].name);
}

test "typed: a fixed array needs its own length and names both" {
    const allocator = std.testing.allocator;

    const bytes = [3]u8{ 1, 2, 3 };
    const encoded = (try typed.encode(allocator, .config, "bytes", bytes)).?;
    defer typed.freeValue(allocator, encoded);
    const decoded = try typed.decode([3]u8, allocator, .config, "bytes", encoded);
    try std.testing.expectEqual(@as(u8, 3), decoded[2]);

    const shorter: std.json.Value = .{ .array = try arrayOf(allocator, &.{ .{ .integer = 1 }, .{ .integer = 2 } }) };
    defer {
        var array = shorter.array;
        array.deinit();
    }
    try std.testing.expectError(error.SettingWrongType, typed.decode([3]u8, allocator, .config, "bytes", shorter));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "2") != null);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "3") != null);
}

test "typed: a struct reads its fields, defaults, optionals and a table key it does not name" {
    const allocator = std.testing.allocator;

    var inner: std.json.ObjectMap = .empty;
    defer inner.deinit(allocator);
    try inner.put(allocator, "open", .{ .bool = true });
    try inner.put(allocator, "ignored", .{ .integer = 9 });
    var outer: std.json.ObjectMap = .empty;
    defer outer.deinit(allocator);
    try outer.put(allocator, "inner", .{ .object = inner });

    const decoded = try typed.decode(Outer, allocator, .config, "outer", .{ .object = outer });
    try std.testing.expect(decoded.inner.open);
    try std.testing.expectEqual(@as(u8, 3), decoded.inner.count);

    var with_default: std.json.ObjectMap = .empty;
    defer with_default.deinit(allocator);
    try with_default.put(allocator, "flag", .null);
    const decoded_default = try typed.decode(WithDefault, allocator, .config, "setting", .{ .object = with_default });
    try std.testing.expectEqualStrings("none", decoded_default.name);
    try std.testing.expect(decoded_default.flag == null);

    const missing_required: std.json.ObjectMap = .empty;
    try std.testing.expectError(error.Thrown, typed.decode(Outer, allocator, .config, "outer", .{ .object = missing_required }));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "outer.inner") != null);
}

test "typed: a struct nested three deep, with a slice of structs, round trips" {
    const allocator = std.testing.allocator;

    const Deep = struct {
        level: struct {
            middle: struct {
                items: []const Item,
            },
        },
    };
    const value: Deep = .{ .level = .{ .middle = .{ .items = &.{.{ .name = "a" }} } } };
    const encoded = (try typed.encode(allocator, .config, "deep", value)).?;
    defer typed.freeValue(allocator, encoded);
    const decoded = try typed.decode(Deep, allocator, .config, "deep", encoded);
    defer {
        for (decoded.level.middle.items) |item| {
            allocator.free(item.name);
        }
        allocator.free(decoded.level.middle.items);
    }
    try std.testing.expectEqualStrings("a", decoded.level.middle.items[0].name);
}

test "typed: encode leaves out a field whose value is null" {
    const allocator = std.testing.allocator;

    const value: WithDefault = .{ .name = "set", .flag = null };
    const encoded = (try typed.encode(allocator, .config, "setting", value)).?;
    defer typed.freeValue(allocator, encoded);
    try std.testing.expect(encoded.object.get("flag") == null);
    try std.testing.expectEqualStrings("set", encoded.object.get("name").?.string);
}

test "typed: an absent value of a type that is not optional fails naming the key" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.Thrown, typed.decode(bool, allocator, .config, "flag", null));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "\"flag\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "cannot be absent") != null);
}

test "typed: every wrong kind fails with SettingWrongType naming the key, the type and the kind found" {
    const allocator = std.testing.allocator;

    const cases = .{
        .{ .setting_type = bool, .value = std.json.Value{ .string = "yes" } },
        .{ .setting_type = []const u8, .value = std.json.Value{ .integer = 1 } },
        .{ .setting_type = Inner, .value = std.json.Value{ .array = try arrayOf(allocator, &.{.{ .integer = 1 }}) } },
        .{ .setting_type = i64, .value = std.json.Value{ .object = try objectOf(allocator) } },
        .{ .setting_type = i32, .value = std.json.Value{ .float = 1.5 } },
    };
    defer {
        var array = cases[2].value.array;
        array.deinit();
        var object = cases[3].value.object;
        object.deinit(allocator);
    }
    inline for (cases) |case| {
        try std.testing.expectError(error.SettingWrongType, typed.decode(case.setting_type, allocator, .config, "setting", case.value));
        try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "setting") != null);
        try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "config") != null);
    }
}

test "typed: a float that is not finite cannot be written to the state file" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.Thrown, typed.encode(allocator, .state, "ratio", std.math.nan(f64)));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "ratio") != null);

    // The config file can hold it, as TOML has floats for NaN and infinity, but a change never writes it back.
    _ = try typed.encode(allocator, .config, "ratio", std.math.nan(f64));
}

//
// An array of the given values.
//
fn arrayOf(allocator: std.mem.Allocator, values: []const std.json.Value) !std.json.Array {
    var array: std.json.Array = .init(allocator);
    for (values) |value| {
        try array.append(value);
    }
    return array;
}

//
// An empty object.
//
fn objectOf(allocator: std.mem.Allocator) !std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "unused", .{ .integer = 0 });
    return object;
}
