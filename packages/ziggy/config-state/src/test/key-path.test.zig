//
// Dotted key paths: splitting one, reading the value at one and writing one while keeping every other key.
//

const std = @import("std");
const key_path = @import("config_state").key_path;
const typed = @import("config_state").typed;
const utils = @import("utils");

test "key path: splits one key and three" {
    const allocator = std.testing.allocator;

    const one = try key_path.split(allocator, "sidebar");
    defer allocator.free(one);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("sidebar", one[0]);

    const three = try key_path.split(allocator, "sidebar.left.open");
    defer allocator.free(three);
    try std.testing.expectEqual(@as(usize, 3), three.len);
    try std.testing.expectEqualStrings("sidebar", three[0]);
    try std.testing.expectEqualStrings("left", three[1]);
    try std.testing.expectEqualStrings("open", three[2]);
}

test "key path: an empty path and each empty key fail naming the path" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.Thrown, key_path.split(allocator, ""));
    for ([_][]const u8{ "a..b", ".a", "a." }) |path| {
        try std.testing.expectError(error.Thrown, key_path.split(allocator, path));
        try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), path) != null);
    }
}

test "key path: lookup finds a value three tables deep and misses an absent key at each depth" {
    const allocator = std.testing.allocator;

    const values = try nestedValues(allocator);
    defer freeNestedValues(allocator, values);
    const keys = try key_path.split(allocator, "a.b.c");
    defer allocator.free(keys);
    const found = try key_path.lookup(values, .config, keys);
    try std.testing.expectEqual(@as(i64, 1), found.?.integer);

    const missing_keys = try key_path.split(allocator, "missing");
    defer allocator.free(missing_keys);
    try std.testing.expect(try key_path.lookup(values, .config, missing_keys) == null);
    const a_missing_keys = try key_path.split(allocator, "a.missing");
    defer allocator.free(a_missing_keys);
    try std.testing.expect(try key_path.lookup(values, .config, a_missing_keys) == null);
    const deep_missing_keys = try key_path.split(allocator, "a.b.missing");
    defer allocator.free(deep_missing_keys);
    try std.testing.expect(try key_path.lookup(values, .config, deep_missing_keys) == null);
}

test "key path: lookup through a value that is not a table fails naming the key path" {
    const allocator = std.testing.allocator;

    const values = try nestedValues(allocator);
    defer freeNestedValues(allocator, values);
    const keys = try key_path.split(allocator, "a.b.c.d");
    defer allocator.free(keys);
    try std.testing.expectError(error.Thrown, key_path.lookup(values, .config, keys));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "a.b.c") != null);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "a table") != null);
}

test "key path: put sets three tables deep, replaces, removes, and keeps every other key" {
    const allocator = std.testing.allocator;

    const values = try nestedValues(allocator);
    defer freeNestedValues(allocator, values);
    const keys = try key_path.split(allocator, "a.b.c");
    defer allocator.free(keys);

    const changed = try key_path.put(allocator, values, .config, keys, .{ .integer = 5 });
    defer freeBorrowedObject(allocator, changed);
    try std.testing.expectEqual(@as(i64, 5), (try key_path.lookup(changed, .config, keys)).?.integer);
    const other_keys = try key_path.split(allocator, "a.b.other");
    defer allocator.free(other_keys);
    try std.testing.expectEqual(@as(i64, 2), (try key_path.lookup(changed, .config, other_keys)).?.integer);
    const top_keys = try key_path.split(allocator, "top");
    defer allocator.free(top_keys);
    try std.testing.expectEqualStrings("x", (try key_path.lookup(changed, .config, top_keys)).?.string);

    // The values it was given are untouched.
    try std.testing.expectEqual(@as(i64, 1), (try key_path.lookup(values, .config, keys)).?.integer);

    const new_keys = try key_path.split(allocator, "new.deeper.key");
    defer allocator.free(new_keys);
    const created = try key_path.put(allocator, values, .config, new_keys, .{ .bool = true });
    defer freeCreatedPath(allocator, created);
    try std.testing.expect((try key_path.lookup(created, .config, new_keys)).?.bool);
    try std.testing.expectEqual(@as(i64, 2), (try key_path.lookup(created, .config, other_keys)).?.integer);

    const removed = try key_path.put(allocator, changed, .config, keys, null);
    defer freeBorrowedObject(allocator, removed);
    try std.testing.expect(try key_path.lookup(removed, .config, keys) == null);
    try std.testing.expectEqual(@as(i64, 2), (try key_path.lookup(removed, .config, other_keys)).?.integer);
}

test "key path: put through a value that is not a table fails naming the key" {
    const allocator = std.testing.allocator;

    const values = try nestedValues(allocator);
    defer freeNestedValues(allocator, values);
    const keys = try key_path.split(allocator, "top.deeper");
    defer allocator.free(keys);
    try std.testing.expectError(error.Thrown, key_path.put(allocator, values, .config, keys, .{ .integer = 1 }));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "top") != null);
}

//
// The values every test starts from: a value three tables deep, another key beside it, and a top-level string.
//
fn nestedValues(allocator: std.mem.Allocator) !std.json.ObjectMap {
    var inner: std.json.ObjectMap = .empty;
    try inner.put(allocator, "c", .{ .integer = 1 });
    try inner.put(allocator, "other", .{ .integer = 2 });
    var middle: std.json.ObjectMap = .empty;
    try middle.put(allocator, "b", .{ .object = inner });
    var outer: std.json.ObjectMap = .empty;
    try outer.put(allocator, "a", .{ .object = middle });
    try outer.put(allocator, "top", .{ .string = "x" });
    return outer;
}

//
// Frees the maps of the values nestedValues builds. Their keys are literals.
//
fn freeNestedValues(allocator: std.mem.Allocator, values: std.json.ObjectMap) void {
    var outer = values;
    var middle = outer.get("a").?.object;
    var inner = middle.get("b").?.object;
    inner.deinit(allocator);
    middle.deinit(allocator);
    outer.deinit(allocator);
}

//
// Frees the maps key_path.put created for a new top-level key: the top map and the maps of the new path. The values it shares
// with the tree it was given are left alone.
//
fn freeCreatedPath(allocator: std.mem.Allocator, values: std.json.ObjectMap) void {
    var owned = values;
    var new_values = owned.get("new").?.object;
    var deeper = new_values.get("deeper").?.object;
    deeper.deinit(allocator);
    new_values.deinit(allocator);
    owned.deinit(allocator);
}

//
// Frees the maps of a tree key_path.put returned. Its keys and values are borrowed, so only the maps go.
//
fn freeBorrowedObject(allocator: std.mem.Allocator, values: std.json.ObjectMap) void {
    var owned = values;
    var iterator = owned.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* == .object) {
            freeBorrowedObject(allocator, entry.value_ptr.object);
        }
    }
    owned.deinit(allocator);
}
