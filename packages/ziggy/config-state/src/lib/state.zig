//
// The state file: what the app remembers on one computer, stored as nested JSON. It is read into the package's JSON values, edited through
// the typed key-path API and written back whole.
//

const std = @import("std");
const utils = @import("utils");
const errors = utils.errors;
const atomic_file = @import("atomic-file.zig");
const typed = @import("typed.zig");
const key_path = @import("key-path.zig");

//
// What was read from the state file: its values and a problem when it could not be read.
//
pub const StateRead = struct {
    // The file's values, empty when it is missing or unreadable.
    values: std.json.ObjectMap,
    // Why the file could not be read, or null when it read.
    problem: ?[]const u8,
    // The parsed value tree `values` points into, and the arena that owns
    // it. Null when the file is missing or did not parse. The caller must
    // call `deinit` when it is done with `values`.
    parsed: ?std.json.Parsed(std.json.Value) = null,

    /// Frees the parsed value tree that `values` points into and the problem's text.
    pub fn deinit(self: *StateRead, allocator: std.mem.Allocator) void {
        if (self.parsed) |*parsed| {
            parsed.deinit();
            self.parsed = null;
            self.values = .empty;
        }
        if (self.problem) |problem| {
            allocator.free(problem);
            self.problem = null;
        }
    }
};

//
// The most of the state file that is read, so a wrong file cannot exhaust memory.
//
pub const read_limit_bytes: u32 = 16 * 1024 * 1024;

//
// Parses the state file's text. `error.OutOfMemory` is returned as it is; any other failure gives empty values and a problem saying what
// was wrong.
//
pub fn parse(allocator: std.mem.Allocator, text: []const u8) !StateRead {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{
        .duplicate_field_behavior = .use_last,
        // Copy every string into the parsed tree, so the caller's text can
        // be freed as soon as this returns.
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{
            .values = .empty,
            .problem = try std.fmt.allocPrint(allocator, "it is not JSON ({s})", .{@errorName(err)}),
        },
    };
    if (parsed.value != .object) {
        parsed.deinit();
        return .{
            .values = .empty,
            .problem = try allocator.dupe(u8, "it holds JSON that is not an object"),
        };
    }
    return .{
        .values = parsed.value.object,
        .problem = null,
        .parsed = parsed,
    };
}

//
// Writes the state values as JSON, indented two spaces.
//
pub fn format(allocator: std.mem.Allocator, values: std.json.ObjectMap) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = values }, .{ .whitespace = .indent_2 });
}

/// Frees the segment list `key_path.split` allocated. The segments themselves
/// are slices into the key path, which the caller owns.
fn freeSegments(allocator: std.mem.Allocator, segments: []const []const u8) void {
    allocator.free(segments);
}

//
// Reads the state file. A missing file is empty values and no problem; a file over `read_limit_bytes` is empty values and a problem.
//
pub fn read(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !StateRead {
    std.debug.assert(path.len > 0);
    const text = atomic_file.readLimited(allocator, io, path, read_limit_bytes) catch |err| switch (err) {
        error.FileTooLarge => return .{
            .values = .empty,
            .problem = try allocator.dupe(u8, "the file is larger than 16 MiB"),
        },
        else => return err,
    };
    const file_text = text orelse return .{
        .values = .empty,
        .problem = null,
    };
    // `parse` copies every string out of the text, so the file's bytes are
    // freed once the tree is built.
    defer allocator.free(file_text);
    return parse(allocator, file_text);
}

//
// The values a change works on, read under the update lock.
//
pub const ChangeValues = struct {
    // The file the change works on.
    file: typed.FileKind,
    // The values the change reads and writes.
    values: *std.json.ObjectMap,
};

//
// The values a change works on, handed to it without a JSON type in the type an app is handed.
//
pub const Values = struct {
    // Points at a ChangeValues, valid only during the change's run.
    state: *anyopaque,

    //
    // Reads a value of the type the caller names.
    //
    pub fn get(self: Values, allocator: std.mem.Allocator, comptime T: type, key_path_text: []const u8) !T {
        const change_values = asChangeValues(self);
        const keys = try key_path.split(allocator, key_path_text);
        defer allocator.free(keys);
        const value = try key_path.lookup(change_values.values.*, change_values.file, keys);
        return typed.decode(T, allocator, change_values.file, key_path_text, value);
    }

    //
    // Writes a value at a key path. A null removes the key.
    //
    pub fn set(self: Values, allocator: std.mem.Allocator, key_path_text: []const u8, value: anytype) !void {
        const change_values = asChangeValues(self);
        const encoded = try typed.encode(allocator, change_values.file, key_path_text, value);
        errdefer {
            if (encoded) |encoded_value| {
                typed.freeValue(allocator, encoded_value);
            }
        }
        try setOwnedValue(allocator, self, key_path_text, encoded);
    }
};

//
// The ChangeValues behind a Values.
//
fn asChangeValues(values: Values) *ChangeValues {
    return @ptrCast(@alignCast(values.state));
}

//
// Puts a value the change owns at a key path, so the tree frees it with the rest of its values.
//
fn setOwnedValue(allocator: std.mem.Allocator, values: Values, key_path_text: []const u8, value: ?std.json.Value) !void {
    const change_values = asChangeValues(values);
    const keys = try key_path.split(allocator, key_path_text);
    defer allocator.free(keys);
    change_values.values.* = try key_path.putOwned(allocator, change_values.values.*, change_values.file, keys, value);
}

//
// A random version 4 UUID, which names a copy of an unreadable file so that an earlier copy is never replaced.
//
fn randomUUID(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    var generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    return generator.generate(allocator, io);
}

//
// What a state update reads and writes, as a value the atomic update can call.
//
fn StateChange(comptime ChangeT: type) type {
    return struct {
        // The file's path.
        path: []const u8,
        // The caller's change.
        change: ChangeT,

        //
        // Reads the file's values, runs the change on them and returns the new text. An unreadable file's bytes are kept beside it as
        // `<file>.unreadable-<uuid>` before the change starts from empty values, so a write never drops what the file held.
        //
        pub fn run(self: *const @This(), allocator: std.mem.Allocator, io: std.Io, current: ?[]const u8) ![]const u8 {
            var read_result: StateRead = .{ .values = .empty, .problem = null };
            defer read_result.deinit(allocator);
            if (current) |bytes| {
                read_result = try parse(allocator, bytes);
                if (read_result.problem != null) {
                    const backup_uuid = try randomUUID(allocator, io);
                    defer allocator.free(backup_uuid);

                    const backup_path = try std.mem.concat(allocator, u8, &.{ self.path, ".unreadable-", backup_uuid });
                    defer allocator.free(backup_path);

                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = backup_path, .data = bytes });
                    read_result.values = .empty;
                }
            }
            var values = (try typed.cloneValue(allocator, .{ .object = read_result.values })).object;
            var change_values = ChangeValues{ .file = .state, .values = &values };
            defer typed.freeValue(allocator, .{ .object = change_values.values.* });
            try self.change.run(allocator, Values{ .state = &change_values });
            return format(allocator, change_values.values.*);
        }
    };
}

//
// Updates the state file: the read, every write the change makes and the rename all happen while the update lock is held.
//
pub fn updateValues(allocator: std.mem.Allocator, io: std.Io, path: []const u8, change: anytype) !void {
    std.debug.assert(path.len > 0);
    const Change = StateChange(@TypeOf(change));
    try atomic_file.update(allocator, io, path, .{ .limit_bytes = read_limit_bytes, .retries = 3 }, Change{ .path = path, .change = change });
}

//
// Reads the value at a key path, or null when it is absent.
//
pub fn readValue(allocator: std.mem.Allocator, io: std.Io, target: key_path.KeyTarget) !?std.json.Value {
    var read_result = try read(allocator, io, target.path);
    defer read_result.deinit(allocator);
    const keys = try key_path.split(allocator, target.key_path);
    defer freeSegments(allocator, keys);
    const found = (try key_path.lookup(read_result.values, .state, keys)) orelse return null;
    // The found value points into the parsed tree, which `deinit` frees, so
    // the caller gets a copy of its own.
    return try typed.cloneValue(allocator, found);
}

//
// Writes one value at a key path. A null removes the key.
//
pub fn writeValue(allocator: std.mem.Allocator, io: std.Io, target: key_path.KeyTarget, value: ?std.json.Value) !void {
    const WriteChange = struct {
        // The key path to write.
        key_path: []const u8,
        // The value to write, or null to remove the key.
        value: ?std.json.Value,

        //
        // Puts the one value.
        //
        pub fn run(self: *const @This(), change_allocator: std.mem.Allocator, values: Values) !void {
            const owned_value = if (self.value) |raw_value| try typed.cloneValue(change_allocator, raw_value) else null;
            errdefer {
                if (owned_value) |value_to_free| {
                    typed.freeValue(change_allocator, value_to_free);
                }
            }
            try setOwnedValue(change_allocator, values, self.key_path, owned_value);
        }
    };
    try updateValues(allocator, io, target.path, WriteChange{ .key_path = target.key_path, .value = value });
}

//
// Reads a value of the type the caller names.
//
pub fn get(comptime T: type, allocator: std.mem.Allocator, io: std.Io, state_path: []const u8, key_path_text: []const u8) !T {
    std.debug.assert(state_path.len > 0);
    // The parsed tree is temporary. `typed.decode` copies every string into
    // `allocator`, so the decoded value outlives it.
    var read_result = try read(allocator, io, state_path);
    defer read_result.deinit(allocator);
    const keys = try key_path.split(allocator, key_path_text);
    defer freeSegments(allocator, keys);
    const value = try key_path.lookup(read_result.values, .state, keys);
    return typed.decode(T, allocator, .state, key_path_text, value);
}

//
// Runs a change on the file's values under the update lock. A change is a value with `run(self, allocator, values: Values) !void`; when
// it fails, nothing is written.
//
pub fn update(allocator: std.mem.Allocator, io: std.Io, state_path: []const u8, change: anytype) !void {
    try updateValues(allocator, io, state_path, change);
}

//
// Writes one value at a key path. A null removes the key.
//
pub fn set(allocator: std.mem.Allocator, io: std.Io, state_path: []const u8, key_path_text: []const u8, value: anytype) !void {
    const SetChange = struct {
        // The key path to write.
        key_path: []const u8,
        // The value to write.
        value: @TypeOf(value),

        //
        // Writes the one value.
        //
        pub fn run(self: *const @This(), change_allocator: std.mem.Allocator, values: Values) !void {
            try values.set(change_allocator, self.key_path, self.value);
        }
    };
    try update(allocator, io, state_path, SetChange{ .key_path = key_path_text, .value = value });
}

//
// How the state file is, for the log line the main thread writes as it starts.
//
pub const StateStatus = union(enum) {
    // The file exists and reads.
    present,
    // The file does not exist yet.
    missing,
    // The file exists but could not be read, with the problem.
    unreadable: []const u8,
};

//
// Reports whether the state file is present, missing or unreadable.
//
pub fn status(allocator: std.mem.Allocator, io: std.Io, state_path: []const u8) !StateStatus {
    std.debug.assert(state_path.len > 0);
    const text = atomic_file.readLimited(allocator, io, state_path, read_limit_bytes) catch |err| switch (err) {
        error.FileTooLarge => return .{ .unreadable = try allocator.dupe(u8, "the file is larger than 16 MiB") },
        else => return err,
    };
    const file_text = text orelse return .missing;
    // `parse` copies every string out of the text, so it is freed here.
    defer allocator.free(file_text);
    var read_result = try parse(allocator, file_text);
    defer read_result.deinit(allocator);
    if (read_result.problem) |problem| {
        return .{ .unreadable = try allocator.dupe(u8, problem) };
    }
    return .present;
}
