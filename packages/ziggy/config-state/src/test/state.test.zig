//
// The state file: parsing it, reading and writing keys, keeping the bytes of an unreadable file, and the atomic updates that make writers
// take turns.
//

const std = @import("std");
const state = @import("config_state").state;
const utils = @import("utils");

test "state: every type round trips through the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Settings = struct { sidebar: struct { open: bool } };
    const Item = struct { name: []const u8 };

    try state.set(allocator, io, path, "flag", true);
    try state.set(allocator, io, path, "count", @as(i64, 12));
    try state.set(allocator, io, path, "ratio", @as(f64, 0.5));
    try state.set(allocator, io, path, "name", "remembered");
    try state.set(allocator, io, path, "settings", Settings{ .sidebar = .{ .open = true } });
    try state.set(allocator, io, path, "items", &[_]Item{ .{ .name = "one" }, .{ .name = "two" } });
    try state.set(allocator, io, path, "removed", @as(?i64, null));

    try std.testing.expect(try state.get(bool, allocator, io, path, "flag"));
    try std.testing.expectEqual(@as(i64, 12), try state.get(i64, allocator, io, path, "count"));
    try std.testing.expectEqual(@as(f64, 0.5), try state.get(f64, allocator, io, path, "ratio"));
    const name = try state.get([]const u8, allocator, io, path, "name");
    defer allocator.free(name);
    try std.testing.expectEqualStrings("remembered", name);
    try std.testing.expect((try state.get(Settings, allocator, io, path, "settings")).sidebar.open);
    const items = try state.get([]const Item, allocator, io, path, "items");
    defer {
        for (items) |item| {
            allocator.free(item.name);
        }
        allocator.free(items);
    }
    try std.testing.expectEqualStrings("two", items[1].name);
    try std.testing.expectEqual(@as(?i64, null), try state.get(?i64, allocator, io, path, "removed"));

    const text = try fileText(allocator, path);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\n  ") != null);
}

test "state: a missing key is null for an optional type and an error otherwise" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);

    const allocator = std.testing.allocator;

    try std.testing.expectEqual(@as(?i64, null), try state.get(?i64, allocator, std.testing.io, path, "missing"));
    try std.testing.expectError(error.Thrown, state.get(i64, allocator, std.testing.io, path, "missing"));
}

test "state: a value of the wrong type is named" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);
    try writeFile(path, "{\"count\":\"text\"}");

    try std.testing.expectError(error.SettingWrongType, state.get(i64, std.testing.allocator, std.testing.io, path, "count"));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "state") != null);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "a string") != null);
}

test "state: an unreadable file's bytes are kept beside it by the first write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);
    try writeFile(path, "not json");

    const allocator = std.testing.allocator;

    try state.set(allocator, std.testing.io, path, "a", @as(i64, 1));
    try std.testing.expectEqual(@as(i64, 1), try state.get(i64, allocator, std.testing.io, path, "a"));
    const backups = try backupNames(allocator, directory_path);
    defer {
        for (backups) |name| {
            allocator.free(name);
        }
        allocator.free(backups);
    }
    try std.testing.expectEqual(@as(usize, 1), backups.len);
    const backup_text = try fileText(allocator, backups[0]);
    defer allocator.free(backup_text);
    try std.testing.expectEqualStrings("not json", backup_text);

    try writeFile(path, "also not json");
    try state.set(allocator, std.testing.io, path, "b", @as(i64, 2));
    const more_backups = try backupNames(allocator, directory_path);
    defer {
        for (more_backups) |name| {
            allocator.free(name);
        }
        allocator.free(more_backups);
    }
    try std.testing.expectEqual(@as(usize, 2), more_backups.len);
}

test "state: parse reports text that is not JSON and JSON that is not an object" {
    const allocator = std.testing.allocator;

    var not_json = try state.parse(allocator, "not json");
    defer not_json.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), not_json.values.count());
    try std.testing.expect(std.mem.indexOf(u8, not_json.problem.?, "it is not JSON") != null);

    var not_object = try state.parse(allocator, "[1, 2]");
    defer not_object.deinit(allocator);
    try std.testing.expectEqualStrings("it holds JSON that is not an object", not_object.problem.?);

    var good = try state.parse(allocator, "{\"a\":1}");
    defer good.deinit(allocator);
    try std.testing.expect(good.problem == null);
    try std.testing.expectEqual(@as(i64, 1), good.values.get("a").?.integer);
}

test "state: status is missing, present and unreadable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);

    const allocator = std.testing.allocator;

    try std.testing.expect((try state.status(allocator, std.testing.io, path)) == .missing);
    try writeFile(path, "{\"a\":1}");
    try std.testing.expect((try state.status(allocator, std.testing.io, path)) == .present);
    try writeFile(path, "not json");
    const unreadable = try state.status(allocator, std.testing.io, path);
    try std.testing.expect(unreadable == .unreadable);
    defer allocator.free(unreadable.unreadable);
    try std.testing.expect(std.mem.indexOf(u8, unreadable.unreadable, "it is not JSON") != null);
}

test "state: a file over the limit reads as a problem and refuses a write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);

    const allocator = std.testing.allocator;
    const big = try allocator.alloc(u8, state.read_limit_bytes + 1);
    defer allocator.free(big);
    @memset(big, 'a');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "state.json", .data = big });

    var read_result = try state.read(allocator, std.testing.io, path);
    defer read_result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), read_result.values.count());
    try std.testing.expect(std.mem.indexOf(u8, read_result.problem.?, "larger than 16 MiB") != null);

    try std.testing.expectError(error.FileTooLarge, state.set(allocator, std.testing.io, path, "a", @as(i64, 1)));
    const bytes = try fileText(allocator, path);
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, big.len), bytes.len);
}

test "state: writing a float that is not finite fails and leaves the file unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);
    try writeFile(path, "{\"kept\":1}");

    const allocator = std.testing.allocator;
    try std.testing.expectError(error.Thrown, state.set(allocator, std.testing.io, path, "ratio", std.math.nan(f64)));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "ratio") != null);
    const text = try fileText(allocator, path);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{\"kept\":1}", text);
}

test "state: two threads appending to one list keep every item" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);

    var first_errors: ?anyerror = null;
    var second_errors: ?anyerror = null;
    const first = try std.Thread.spawn(.{}, appendThread, .{ path, "first", &first_errors });
    const second = try std.Thread.spawn(.{}, appendThread, .{ path, "second", &second_errors });
    first.join();
    second.join();
    try std.testing.expect(first_errors == null);
    try std.testing.expect(second_errors == null);

    const list = (try state.get(?[]const []const u8, std.testing.allocator, std.testing.io, path, "shared.items")).?;
    defer {
        for (list) |item| {
            std.testing.allocator.free(item);
        }
        std.testing.allocator.free(list);
    }
    try std.testing.expectEqual(@as(usize, 20), list.len);
}

test "state: two writers of different keys both keep every change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);

    var first_errors: ?anyerror = null;
    var second_errors: ?anyerror = null;
    const first = try std.Thread.spawn(.{}, writerThread, .{ path, "first", &first_errors });
    const second = try std.Thread.spawn(.{}, writerThread, .{ path, "second", &second_errors });
    first.join();
    second.join();
    try std.testing.expect(first_errors == null);
    try std.testing.expect(second_errors == null);

    const allocator = std.testing.allocator;
    var number: usize = 0;
    while (number < 100) : (number += 1) {
        const first_key = try std.fmt.allocPrint(allocator, "first.k{d}", .{number});
        defer allocator.free(first_key);
        const second_key = try std.fmt.allocPrint(allocator, "second.k{d}", .{number});
        defer allocator.free(second_key);
        try std.testing.expectEqual(@as(i64, @intCast(number)), try state.get(i64, allocator, std.testing.io, path, first_key));
        try std.testing.expectEqual(@as(i64, @intCast(number)), try state.get(i64, allocator, std.testing.io, path, second_key));
    }
}

test "state: every allocation failure of parse, get, set and update is returned" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "state.json" });
    defer std.testing.allocator.free(path);
    try writeFile(path, "{\"a\":1}");

    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkParse, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkGet, .{path});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkSet, .{path});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkUpdate, .{path});
}

//
// Parses text, letting an allocation failure out.
//
fn checkParse(_: std.mem.Allocator) !void {
    var read_result = try state.parse(std.testing.allocator, "{\"a\":1}");
    read_result.deinit(std.testing.allocator);
}

//
// Reads a value, letting an allocation failure out.
//
fn checkGet(_: std.mem.Allocator, path: []const u8) !void {
    _ = try state.get(?i64, std.testing.allocator, std.testing.io, path, "a");
}

//
// Writes a value, letting an allocation failure out.
//
fn checkSet(_: std.mem.Allocator, path: []const u8) !void {
    try state.set(std.testing.allocator, std.testing.io, path, "b", @as(i64, 2));
}

//
// Runs a change, letting an allocation failure out.
//
fn checkUpdate(_: std.mem.Allocator, path: []const u8) !void {
    try state.update(std.testing.allocator, std.testing.io, path, SetOne{});
}

//
// Appends 10 of its items to `shared.items` from a thread with an allocator and an Io of its own, pausing a random
// moment between writes so the two threads do not write back to back.
//
fn appendThread(path: []const u8, prefix: []const u8, failure: *?anyerror) void {
    var thread_allocator: utils.thread_allocator.ThreadAllocator = .init;
    defer thread_allocator.deinit();
    const thread_gpa = thread_allocator.allocator();
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = thread_gpa;
    defer threaded.deinit();
    const io = threaded.io();

    const allocator = std.testing.allocator;
    var number: usize = 0;
    while (number < 10) : (number += 1) {
        if (number > 0) {
            pauseBeforeNextWrite(io);
        }
        const item = std.fmt.allocPrint(allocator, "{s} {d}", .{ prefix, number }) catch @panic("out of memory building an item");
        defer allocator.free(item);
        state.update(allocator, io, path, ListAppend{ .item = item }) catch |err| {
            failure.* = err;
            return;
        };
    }
}

//
// Sleeps for a random moment of up to 25 milliseconds, so another writer has a turn before the next write.
//
fn pauseBeforeNextWrite(io: std.Io) void {
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);

    const pause_ms = std.mem.readInt(u64, &random_bytes, .little) % 25;
    const pause_nanoseconds = pause_ms * std.time.ns_per_ms;
    const pause: std.Io.Duration = .fromNanoseconds(@intCast(pause_nanoseconds));
    io.sleep(pause, .awake) catch @panic("the pause between writes was cancelled");
}

//
// Sets 100 keys of its own from a thread with an allocator and an Io of its own.
//
fn writerThread(path: []const u8, prefix: []const u8, failure: *?anyerror) void {
    var thread_allocator: utils.thread_allocator.ThreadAllocator = .init;
    defer thread_allocator.deinit();
    const thread_gpa = thread_allocator.allocator();
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = thread_gpa;
    defer threaded.deinit();
    const io = threaded.io();

    const allocator = std.testing.allocator;
    var number: usize = 0;
    while (number < 100) : (number += 1) {
        const key = std.fmt.allocPrint(allocator, "{s}.k{d}", .{ prefix, number }) catch @panic("out of memory building a key");
        defer allocator.free(key);
        state.set(allocator, io, path, key, @as(i64, @intCast(number))) catch |err| {
            failure.* = err;
            return;
        };
    }
}

//
// Appends one item to the list `shared.items`.
//
const ListAppend = struct {
    // The item to append.
    item: []const u8,

    //
    // Reads the list, appends the item and writes the list back.
    //
    pub fn run(self: *const @This(), allocator: std.mem.Allocator, values: state.Values) !void {
        const existing = try values.get(allocator, ?[]const []const u8, "shared.items");
        defer {
            if (existing) |existing_items| {
                for (existing_items) |item| {
                    allocator.free(item);
                }
                allocator.free(existing_items);
            }
        }
        var items: std.ArrayList([]const u8) = .empty;
        defer items.deinit(allocator);
        if (existing) |existing_items| {
            for (existing_items) |item| {
                try items.append(allocator, item);
            }
        }
        try items.append(allocator, self.item);
        try values.set(allocator, "shared.items", items.items);
    }
};

//
// Sets one key.
//
const SetOne = struct {
    //
    // Sets the key.
    //
    pub fn run(self: *const @This(), allocator: std.mem.Allocator, values: state.Values) !void {
        _ = self;
        try values.set(allocator, "b", @as(i64, 2));
    }
};

//
// The paths of the copies the writes kept of an unreadable file, in the directory.
//
fn backupNames(allocator: std.mem.Allocator, directory_path: []const u8) ![]const []const u8 {
    var directory = try std.Io.Dir.cwd().openDir(std.testing.io, directory_path, .{ .iterate = true });
    defer directory.close(std.testing.io);
    var walker = try directory.walk(allocator);
    defer walker.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) {
            continue;
        }
        if (std.mem.indexOf(u8, entry.path, ".unreadable-") != null) {
            try names.append(allocator, try std.fs.path.join(allocator, &.{ directory_path, entry.path }));
        }
    }
    return names.toOwnedSlice(allocator);
}

//
// Writes a file.
//
fn writeFile(path: []const u8, text: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
}

//
// Reads a file's text.
//
fn fileText(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(64 * 1024 * 1024));
}
