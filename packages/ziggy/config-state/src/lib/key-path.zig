//
// Dotted key paths into the nesting of a config or state file: splitting one into its keys, reading the value at one, and writing one while
// keeping every other key.
//

const std = @import("std");
const utils = @import("utils");
const errors = utils.errors;
const typed = @import("typed.zig");

//
// One key of one file, as every internal function that names it takes it, so the path and the key path cannot be swapped.
//
pub const KeyTarget = struct {
    // The file's path.
    path: []const u8,
    // The dotted key path into the file's nesting.
    key_path: []const u8,
};

//
// Splits a dotted key path into its keys, failing with a message naming the path when it is empty or has an empty key.
//
pub fn split(allocator: std.mem.Allocator, key_path: []const u8) ![]const []const u8 {
    if (key_path.len == 0) {
        return errors.throwError("The key path is empty: a key path names at least one key.", .{});
    }
    var keys: std.ArrayList([]const u8) = .empty;
    errdefer keys.deinit(allocator);
    var rest = key_path;
    while (true) {
        const dot = std.mem.indexOfScalar(u8, rest, '.');
        const key = if (dot) |index| rest[0..index] else rest;
        if (key.len == 0) {
            return errors.throwError("The key path \"{s}\" has an empty key.", .{key_path});
        }
        try keys.append(allocator, key);
        if (dot == null) {
            break;
        }
        rest = rest[dot.? + 1 ..];
    }
    return try keys.toOwnedSlice(allocator);
}

//
// A shallow copy of a file's values, which a change can read and write without touching the values it was read from.
//
pub fn copyObject(allocator: std.mem.Allocator, values: std.json.ObjectMap) !std.json.ObjectMap {
    var result: std.json.ObjectMap = .empty;
    try result.ensureTotalCapacity(allocator, values.count());
    var iterator = values.iterator();
    while (iterator.next()) |entry| {
        result.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
    }
    return result;
}

//
// The value at a key path, or null when a key along the way is absent. A key whose value is not a table fails with a message naming the key
// path up to it, the table the walk needed and the kind it found.
//
pub fn lookup(values: std.json.ObjectMap, file: typed.FileKind, keys: []const []const u8) !?std.json.Value {
    std.debug.assert(keys.len > 0);
    var current = std.json.Value{ .object = values };
    for (keys, 0..) |key, index| {
        const found = current.object.get(key) orelse return null;
        if (index == keys.len - 1) {
            return found;
        }
        if (found != .object) {
            return wrongKind(file, keys, index, found);
        }
        current = found;
    }
    return null;
}

//
// A copy of a file's values with the value at the key path, copying only the tables along the path. A null removes the last key. A missing
// table along the way is created, and a key along the way whose value is not a table fails with a message naming the key path up to it.
//
pub fn put(
    allocator: std.mem.Allocator,
    values: std.json.ObjectMap,
    file: typed.FileKind,
    keys: []const []const u8,
    value: ?std.json.Value,
) !std.json.ObjectMap {
    std.debug.assert(keys.len > 0);
    return putAt(allocator, values, file, keys, 0, value, false);
}

//
// Puts a value into a tree that owns its keys and values, freeing the maps along the path and the value the path replaces.
//
pub fn putOwned(
    allocator: std.mem.Allocator,
    values: std.json.ObjectMap,
    file: typed.FileKind,
    keys: []const []const u8,
    value: ?std.json.Value,
) !std.json.ObjectMap {
    std.debug.assert(keys.len > 0);
    const result = try putAt(allocator, values, file, keys, 0, value, true);
    freeReplacedPath(allocator, values, keys, 0);
    return result;
}

//
// Puts a value at one key of the path, with the keys before it already walked. When owned_keys is set, the result owns a copy of every
// key, so the caller can free the tree it replaced.
//
fn putAt(
    allocator: std.mem.Allocator,
    values: std.json.ObjectMap,
    file: typed.FileKind,
    keys: []const []const u8,
    index: usize,
    value: ?std.json.Value,
    comptime owned_keys: bool,
) !std.json.ObjectMap {
    std.debug.assert(index < keys.len);
    const key = keys[index];
    var result: std.json.ObjectMap = .empty;
    errdefer {
        if (owned_keys) {
            freeKeys(allocator, result);
        }
        result.deinit(allocator);
    }
    try result.ensureTotalCapacity(allocator, values.count() + 1);

    if (index == keys.len - 1) {
        var iterator = values.iterator();
        while (iterator.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) {
                continue;
            }
            const copied_key = if (owned_keys) try allocator.dupe(u8, entry.key_ptr.*) else entry.key_ptr.*;
            result.putAssumeCapacity(copied_key, entry.value_ptr.*);
        }
        if (value) |new_value| {
            const new_key = if (owned_keys) try allocator.dupe(u8, key) else key;
            result.putAssumeCapacity(new_key, new_value);
        }
        return result;
    }

    var found: ?std.json.Value = null;
    var iterator = values.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, key)) {
            found = entry.value_ptr.*;
            continue;
        }
        const copied_key = if (owned_keys) try allocator.dupe(u8, entry.key_ptr.*) else entry.key_ptr.*;
        result.putAssumeCapacity(copied_key, entry.value_ptr.*);
    }
    const child_key = if (owned_keys) try allocator.dupe(u8, key) else key;
    errdefer {
        if (owned_keys) {
            allocator.free(child_key);
        }
    }
    if (found) |found_value| {
        if (found_value != .object) {
            return wrongKind(file, keys, index, found_value);
        }
        const child = try putAt(allocator, found_value.object, file, keys, index + 1, value, owned_keys);
        // A removal that empties a table removes the table too, so clearing the last key of a section leaves no empty section.
        if (value == null and child.count() == 0) {
            freeMap(allocator, child, owned_keys);
            // The key was not put in the result, so the result does not own it.
            if (owned_keys) {
                allocator.free(child_key);
            }
            return result;
        }
        result.putAssumeCapacity(child_key, .{ .object = child });
    }
    else {
        const child = try putAt(allocator, .empty, file, keys, index + 1, value, owned_keys);
        if (value == null and child.count() == 0) {
            freeMap(allocator, child, owned_keys);
            // The key was not put in the result, so the result does not own it.
            if (owned_keys) {
                allocator.free(child_key);
            }
            return result;
        }
        result.putAssumeCapacity(child_key, .{ .object = child });
    }
    return result;
}

//
// Frees the maps and keys along a path whose entries were copied, and the value at the end of it.
//
fn freeReplacedPath(
    allocator: std.mem.Allocator,
    values: std.json.ObjectMap,
    keys: []const []const u8,
    index: usize,
) void {
    const key = keys[index];
    if (index == keys.len - 1) {
        if (values.get(key)) |old_value| {
            typed.freeValue(allocator, old_value);
        }
    }
    else if (values.get(key)) |child| {
        if (child == .object) {
            freeReplacedPath(allocator, child.object, keys, index + 1);
        }
    }
    freeKeys(allocator, values);
    var owned = values;
    owned.deinit(allocator);
}

//
// Frees a map's keys and then the map itself.
//
fn freeMap(allocator: std.mem.Allocator, values: std.json.ObjectMap, comptime free_keys: bool) void {
    if (free_keys) {
        freeKeys(allocator, values);
    }
    var owned = values;
    owned.deinit(allocator);
}

//
// Frees every key of a map, leaving its values alone.
//
fn freeKeys(allocator: std.mem.Allocator, values: std.json.ObjectMap) void {
    var iterator = values.iterator();
    while (iterator.next()) |entry| {
        allocator.free(entry.key_ptr.*);
    }
}

//
// Fails with a message naming the key path up to the key that is not a table.
//
fn wrongKind(file: typed.FileKind, keys: []const []const u8, index: usize, found: std.json.Value) errors.ThrownError {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    for (keys[0 .. index + 1], 0..) |key, key_index| {
        if (key_index > 0) {
            writer.writeByte('.') catch break;
        }
        writer.writeAll(key) catch break;
    }
    return errors.throwError(
        "The {s} setting \"{s}\" holds {s}, and the app asked for a table.",
        .{ @tagName(file), writer.buffered(), typed.kindName(found) },
    );
}
