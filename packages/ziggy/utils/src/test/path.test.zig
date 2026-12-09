const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");
const path = utils.path;

//
// Path segments and what Bun's path.posix.join and path.win32.join return for them.
//
const JoinCase = struct {
    // The segments passed to join.
    segments: []const []const u8,

    // What path.posix.join returns.
    posix: []const u8,

    // What path.win32.join returns.
    win32: []const u8,
};

//
// Loads the path.join cases, which are embedded so that the tests run where the source tree is not, such as on a mobile.
//
fn loadJoinCases(allocator: std.mem.Allocator) !std.json.Parsed([]const JoinCase) {
    return std.json.parseFromSlice([]const JoinCase, allocator, @embedFile("fixtures/path-join.json"), .{});
}

test "path.posix.join matches Node for every case" {
    const allocator = std.testing.allocator;
    var cases_parsed = try loadJoinCases(allocator);
    defer cases_parsed.deinit();
    for (cases_parsed.value) |joinCase| {
        errdefer std.debug.print("segments={f}\n", .{std.json.fmt(joinCase.segments, .{})});
        const joined = try path.posix.join(allocator, joinCase.segments);
        defer allocator.free(joined);
        try std.testing.expectEqualStrings(joinCase.posix, joined);
    }
}

test "path.win32.join matches Node for every case" {
    const allocator = std.testing.allocator;
    var cases_parsed = try loadJoinCases(allocator);
    defer cases_parsed.deinit();
    for (cases_parsed.value) |joinCase| {
        errdefer std.debug.print("segments={f}\n", .{std.json.fmt(joinCase.segments, .{})});
        const joined = try path.win32.join(allocator, joinCase.segments);
        defer allocator.free(joined);
        try std.testing.expectEqualStrings(joinCase.win32, joined);
    }
}

test "path.join uses the rules of the platform" {
    const allocator = std.testing.allocator;
    const expected = if (@import("builtin").os.tag == .windows) "a\\b\\c" else "a/b/c";
    const joined = try path.join(allocator, &.{ "a/b", "c" });
    defer allocator.free(joined);
    try std.testing.expectEqualStrings(expected, joined);
}

//
// A path and what Node's path.posix and path.win32 functions return for it (Node's own documentation and
// test/parallel/test-path-dirname.js, test-path-basename.js and test-path-extname.js).
//
const NameCase = struct {
    // The path.
    path: []const u8,

    // What the function returns.
    expected: []const u8,
};

test "path.posix.dirname matches Node" {
    const cases = [_]NameCase{
        .{ .path = "/a/b/", .expected = "/a" },
        .{ .path = "/a/b", .expected = "/a" },
        .{ .path = "/a", .expected = "/" },
        .{ .path = "", .expected = "." },
        .{ .path = "/", .expected = "/" },
        .{ .path = "////", .expected = "/" },
        .{ .path = "//a", .expected = "//" },
        .{ .path = "foo", .expected = "." },
        .{ .path = "/foo/bar/baz/asdf/quux", .expected = "/foo/bar/baz/asdf" },
        .{ .path = "photos/one.jpg", .expected = "photos" },
    };
    for (cases) |nameCase| {
        try std.testing.expectEqualStrings(nameCase.expected, path.posix.dirname(nameCase.path));
    }
}

test "path.win32.dirname matches Node" {
    const cases = [_]NameCase{
        .{ .path = "c:\\", .expected = "c:\\" },
        .{ .path = "c:\\foo", .expected = "c:\\" },
        .{ .path = "c:\\foo\\", .expected = "c:\\" },
        .{ .path = "c:\\foo\\bar", .expected = "c:\\foo" },
        .{ .path = "c:\\foo\\bar\\baz", .expected = "c:\\foo\\bar" },
        .{ .path = "\\", .expected = "\\" },
        .{ .path = "\\foo", .expected = "\\" },
        .{ .path = "c:", .expected = "c:" },
        .{ .path = "c:foo", .expected = "c:" },
        .{ .path = "\\\\unc\\share", .expected = "\\\\unc\\share" },
        .{ .path = "\\\\unc\\share\\foo", .expected = "\\\\unc\\share\\" },
        .{ .path = "/a/b/", .expected = "/a" },
        .{ .path = "", .expected = "." },
        .{ .path = "foo", .expected = "." },
    };
    for (cases) |nameCase| {
        try std.testing.expectEqualStrings(nameCase.expected, path.win32.dirname(nameCase.path));
    }
}

test "path.posix.basename matches Node" {
    const cases = [_]NameCase{
        .{ .path = "/dir/basename.ext", .expected = "basename.ext" },
        .{ .path = "/basename.ext", .expected = "basename.ext" },
        .{ .path = "basename.ext", .expected = "basename.ext" },
        .{ .path = "basename.ext/", .expected = "basename.ext" },
        .{ .path = "basename.ext//", .expected = "basename.ext" },
        .{ .path = "aaa/bbb", .expected = "bbb" },
        .{ .path = "/aaa/b", .expected = "b" },
        .{ .path = "a", .expected = "a" },
        .{ .path = "", .expected = "" },
        .{ .path = "/", .expected = "" },
        .{ .path = "\\dir\\basename.ext", .expected = "\\dir\\basename.ext" },
    };
    for (cases) |nameCase| {
        try std.testing.expectEqualStrings(nameCase.expected, path.posix.basename(nameCase.path));
    }
}

test "path.win32.basename matches Node" {
    const cases = [_]NameCase{
        .{ .path = "\\dir\\basename.ext", .expected = "basename.ext" },
        .{ .path = "\\basename.ext", .expected = "basename.ext" },
        .{ .path = "basename.ext\\", .expected = "basename.ext" },
        .{ .path = "basename.ext\\\\", .expected = "basename.ext" },
        .{ .path = "foo", .expected = "foo" },
        .{ .path = "aaa\\bbb", .expected = "bbb" },
        .{ .path = "C:", .expected = "" },
        .{ .path = "C:.", .expected = "." },
        .{ .path = "C:\\", .expected = "" },
        .{ .path = "C:\\dir\\base.ext", .expected = "base.ext" },
        .{ .path = "C:basename.ext", .expected = "basename.ext" },
        .{ .path = "/dir/basename.ext", .expected = "basename.ext" },
    };
    for (cases) |nameCase| {
        try std.testing.expectEqualStrings(nameCase.expected, path.win32.basename(nameCase.path));
    }
}

test "path.posix.extname matches Node" {
    const cases = [_]NameCase{
        .{ .path = "", .expected = "" },
        .{ .path = "/path/to/file", .expected = "" },
        .{ .path = "/path/to/file.ext", .expected = ".ext" },
        .{ .path = "/path.to/file.ext", .expected = ".ext" },
        .{ .path = "/path.to/file", .expected = "" },
        .{ .path = "/path.to/.file", .expected = "" },
        .{ .path = "/path.to/.file.ext", .expected = ".ext" },
        .{ .path = "/path/to/f.ext", .expected = ".ext" },
        .{ .path = "/path/to/..ext", .expected = ".ext" },
        .{ .path = "/path/to/..", .expected = "" },
        .{ .path = "file", .expected = "" },
        .{ .path = "file.ext", .expected = ".ext" },
        .{ .path = ".file", .expected = "" },
        .{ .path = ".file.ext", .expected = ".ext" },
        .{ .path = "/file", .expected = "" },
        .{ .path = "file.ext.ext", .expected = ".ext" },
        .{ .path = "file.", .expected = "." },
        .{ .path = ".", .expected = "" },
        .{ .path = "..", .expected = "" },
        .{ .path = "...", .expected = "." },
        .{ .path = "file.ext/", .expected = ".ext" },
        .{ .path = "file\\.ext", .expected = ".ext" },
    };
    for (cases) |nameCase| {
        try std.testing.expectEqualStrings(nameCase.expected, path.posix.extname(nameCase.path));
    }
}

test "path.win32.extname matches Node" {
    const cases = [_]NameCase{
        .{ .path = "C:\\path\\to\\file.ext", .expected = ".ext" },
        .{ .path = "file.ext\\", .expected = ".ext" },
        .{ .path = "file\\", .expected = "" },
        .{ .path = "file.\\\\", .expected = "." },
        .{ .path = ".\\", .expected = "" },
        .{ .path = "..\\", .expected = "" },
        .{ .path = "file\\.ext", .expected = "" },
    };
    for (cases) |nameCase| {
        try std.testing.expectEqualStrings(nameCase.expected, path.win32.extname(nameCase.path));
    }
}

test "path.dirname, path.basename and path.extname use the rules of the platform" {
    const isWindows = @import("builtin").os.tag == .windows;
    try std.testing.expectEqualStrings(if (isWindows) "a" else ".", path.dirname("a\\b.jpg"));
    try std.testing.expectEqualStrings(if (isWindows) "b.jpg" else "a\\b.jpg", path.basename("a\\b.jpg"));
    try std.testing.expectEqualStrings(".jpg", path.extname("a/b.jpg"));
}

test "path.win32.isAbsolute matches Node" {
    // Node's test/parallel/test-path-isabsolute.js.
    try std.testing.expect(path.win32.isAbsolute("/"));
    try std.testing.expect(path.win32.isAbsolute("//"));
    try std.testing.expect(path.win32.isAbsolute("//server"));
    try std.testing.expect(path.win32.isAbsolute("//server/file"));
    try std.testing.expect(path.win32.isAbsolute("\\\\server\\file"));
    try std.testing.expect(path.win32.isAbsolute("\\\\server"));
    try std.testing.expect(path.win32.isAbsolute("\\\\"));
    try std.testing.expect(!path.win32.isAbsolute("c"));
    try std.testing.expect(!path.win32.isAbsolute("c:"));
    try std.testing.expect(path.win32.isAbsolute("c:\\"));
    try std.testing.expect(path.win32.isAbsolute("c:/"));
    try std.testing.expect(path.win32.isAbsolute("c://"));
    try std.testing.expect(path.win32.isAbsolute("C:/Users/"));
    try std.testing.expect(path.win32.isAbsolute("C:\\Users\\"));
    try std.testing.expect(!path.win32.isAbsolute("C:cwd/another"));
    try std.testing.expect(!path.win32.isAbsolute("C:cwd\\another"));
    try std.testing.expect(!path.win32.isAbsolute("directory/directory"));
    try std.testing.expect(!path.win32.isAbsolute("directory\\directory"));
    try std.testing.expect(!path.win32.isAbsolute(""));
}

test "path.posix.isAbsolute matches Node" {
    // Node's test/parallel/test-path-isabsolute.js.
    try std.testing.expect(path.posix.isAbsolute("/home/foo"));
    try std.testing.expect(path.posix.isAbsolute("/home/foo/.."));
    try std.testing.expect(!path.posix.isAbsolute("bar/"));
    try std.testing.expect(!path.posix.isAbsolute("./baz"));
    try std.testing.expect(!path.posix.isAbsolute(""));
}

test "path.isAbsolute uses the rules of the platform" {
    const isWindows = @import("builtin").os.tag == .windows;
    try std.testing.expect(path.isAbsolute("/a"));
    try std.testing.expectEqual(isWindows, path.isAbsolute("c:\\a"));
}

//
// A path and what Bun's path.posix.normalize and path.win32.normalize return for it.
//
const INormalizeCase = struct {
    // The path.
    path: []const u8,

    // What path.posix.normalize returns.
    posix: []const u8,

    // What path.win32.normalize returns.
    win32: []const u8,
};

test "path.posix.normalize and path.win32.normalize match Node" {
    const allocator = std.testing.allocator;
    const cases = [_]INormalizeCase{
        .{ .path = "", .posix = ".", .win32 = "." },
        .{ .path = "abc/..", .posix = ".", .win32 = "." },
        .{ .path = "abc/../..", .posix = "..", .win32 = ".." },
        .{ .path = "../../a", .posix = "../../a", .win32 = "..\\..\\a" },
        .{ .path = "a/../../b", .posix = "../b", .win32 = "..\\b" },
        .{ .path = "../a/..", .posix = "..", .win32 = ".." },
        .{ .path = "/a/../..", .posix = "/", .win32 = "\\" },
        .{ .path = "a/b/../../..", .posix = "..", .win32 = ".." },
        .{ .path = "./", .posix = "./", .win32 = ".\\" },
        .{ .path = "a//b/./c/", .posix = "a/b/c/", .win32 = "a\\b\\c\\" },
        .{ .path = "C:a\\..\\..\\b", .posix = "C:a\\..\\..\\b", .win32 = "C:..\\b" },
        .{ .path = "\\\\server\\share\\..", .posix = "\\\\server\\share\\..", .win32 = "\\\\server\\share\\" },
        .{ .path = "C:\\..\\x", .posix = "C:\\..\\x", .win32 = "C:\\x" },
        .{ .path = "C:", .posix = "C:", .win32 = "C:." },
        .{ .path = "\\", .posix = "\\", .win32 = "\\" },
        .{ .path = "c:/x/../y", .posix = "c:/y", .win32 = "c:\\y" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.path});
        const posix_normalized = try path.posix.normalize(allocator, case.path);
        defer allocator.free(posix_normalized);
        try std.testing.expectEqualStrings(case.posix, posix_normalized);
        const win32_normalized = try path.win32.normalize(allocator, case.path);
        defer allocator.free(win32_normalized);
        try std.testing.expectEqualStrings(case.win32, win32_normalized);
    }
}

test "path.normalize uses the rules of the platform the program runs on" {
    const allocator = std.testing.allocator;

    const expected = if (@import("builtin").os.tag == .windows) "a\\b\\c\\" else "a/b/c/";
    const normalized = try path.normalize(allocator, "a//b/./c/");
    defer allocator.free(normalized);
    try std.testing.expectEqualStrings(expected, normalized);
}

test "path.resolve makes a path absolute against the current directory and drops a trailing separator" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const currentDirectory = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(currentDirectory);

    const resolved_empty = try path.resolve(allocator, io, "");
    defer allocator.free(resolved_empty);
    try std.testing.expectEqualStrings(currentDirectory, resolved_empty);

    const expected_ac = try path.join(allocator, &.{ currentDirectory, "a", "c" });
    defer allocator.free(expected_ac);
    const resolved_ac = try path.resolve(allocator, io, "a/b/../c/");
    defer allocator.free(resolved_ac);
    try std.testing.expectEqualStrings(expected_ac, resolved_ac);

    const expected_x = try path.join(allocator, &.{ currentDirectory, "x" });
    defer allocator.free(expected_x);
    const resolved_x = try path.resolve(allocator, io, "./x");
    defer allocator.free(resolved_x);
    try std.testing.expectEqualStrings(expected_x, resolved_x);

    const resolved_current = try path.resolve(allocator, io, currentDirectory);
    defer allocator.free(resolved_current);
    try std.testing.expectEqualStrings(currentDirectory, resolved_current);

    if (@import("builtin").os.tag == .windows) {
        const resolved_drive = try path.resolve(allocator, io, "C:\\a\\b\\");
        defer allocator.free(resolved_drive);
        try std.testing.expectEqualStrings("C:\\a\\b", resolved_drive);
        const resolved_drive_root = try path.resolve(allocator, io, "C:\\");
        defer allocator.free(resolved_drive_root);
        try std.testing.expectEqualStrings("C:\\", resolved_drive_root);
    }
    else {
        const resolved_absolute = try path.resolve(allocator, io, "/a/b/");
        defer allocator.free(resolved_absolute);
        try std.testing.expectEqualStrings("/a/b", resolved_absolute);
        const resolved_root = try path.resolve(allocator, io, "/");
        defer allocator.free(resolved_root);
        try std.testing.expectEqualStrings("/", resolved_root);
        const resolved_parent = try path.resolve(allocator, io, "/a/b/..");
        defer allocator.free(resolved_parent);
        try std.testing.expectEqualStrings("/a", resolved_parent);
    }
}

//
// A home directory with Windows separators followed by the value's path segments, the input
// Photosphere's photo folders resolve, so that joining them has to normalize the separators. The
// segments add up to more than the first allocation of the list posix.join builds, so that a later
// append has to grow the list and its allocation can fail.
//
const AllocationFailureSegments = [_][]const u8{
    "\\home\\someone",
    "Bilder",
    "Photos",
    "Two Thousand And Twenty Four",
    "Summer Holiday With The Family",
    "Day At The Beach",
    "With The Family And Friends",
    "And More Photos Here",
};

//
// What path.join returns for AllocationFailureSegments with the rules of the platform the program runs on.
//
fn allocationFailureExpected() []const u8 {
    if (builtin.os.tag == .windows) {
        return "\\home\\someone\\Bilder\\Photos\\Two Thousand And Twenty Four" ++
            "\\Summer Holiday With The Family\\Day At The Beach" ++
            "\\With The Family And Friends\\And More Photos Here";
    }
    return "\\home\\someone/Bilder/Photos/Two Thousand And Twenty Four" ++
        "/Summer Holiday With The Family/Day At The Beach" ++
        "/With The Family And Friends/And More Photos Here";
}

//
// Joins the segments with the allocator given and checks the result, so the allocation failures
// check calls this once per allocation that fails.
//
fn joinAndCheck(allocator: std.mem.Allocator) !void {
    const joined = try path.join(allocator, &AllocationFailureSegments);
    defer allocator.free(joined);
    try std.testing.expectEqualStrings(allocationFailureExpected(), joined);
}

//
// Calls path.join with the allocator failing at one allocation, and checks that the result is correct when the call succeeds and
// that everything the failed call allocated was freed.
//
fn checkJoinWithFailingAllocation(failing: *std.testing.FailingAllocator) !void {
    const allocator = failing.allocator();
    if (path.join(allocator, &AllocationFailureSegments)) |joined| {
        defer allocator.free(joined);
        try std.testing.expectEqualStrings(allocationFailureExpected(), joined);
    }
    else |err| {
        try std.testing.expect(err == error.OutOfMemory);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

//
// Checks that path.join frees its temporary list when an allocation fails: every allocation in
// turn fails, then every resize in turn fails, and the testing allocator reports any allocation
// that was not freed.
//
test "path.join frees its temporary list when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, joinAndCheck, .{});

    // The other way the join fails to make room: a list that grows allocates a new buffer instead
    // of resizing the old one.
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const counting_allocator = counting.allocator();
    const counted = try path.join(counting_allocator, &AllocationFailureSegments);
    defer counting_allocator.free(counted);
    var resize_index: usize = 0;
    while (resize_index < counting.resize_index) : (resize_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .resize_fail_index = resize_index,
        });
        try checkJoinWithFailingAllocation(&failing);
    }
}
