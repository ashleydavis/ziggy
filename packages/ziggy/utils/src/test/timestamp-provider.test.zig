const std = @import("std");
const utils = @import("utils");
const timestamp_provider = utils.timestamp_provider;

test "TimestampProvider.now returns the current wall-clock time" {
    const io = std.testing.io;
    var provider: timestamp_provider.TimestampProvider = .{};
    const interface = provider.timestampProvider();
    const before = std.Io.Clock.real.now(io).toMilliseconds();
    const now = interface.now(io);
    const after = std.Io.Clock.real.now(io).toMilliseconds();
    try std.testing.expect(now >= before);
    try std.testing.expect(now <= after);

    // Later than 2020-01-01.
    try std.testing.expect(now > 1577836800000);
}

test "TimestampProvider.dateNow returns the current time as a Date" {
    const io = std.testing.io;
    var provider: timestamp_provider.TimestampProvider = .{};
    const before = std.Io.Clock.real.now(io).toMilliseconds();
    const date = provider.timestampProvider().dateNow(io);
    try std.testing.expect(date.epochMilliseconds >= before);
}

test "Date.toISOString matches JavaScript" {
    const allocator = std.testing.allocator;

    // Values from `new Date(ms).toISOString()` in JavaScript.
    try expectIso(allocator, "1970-01-01T00:00:00.000Z", 0);
    try expectIso(allocator, "2022-01-01T00:00:00.000Z", 1640995200000);
    try expectIso(allocator, "2024-02-29T23:59:59.999Z", 1709251199999);
    try expectIso(allocator, "2001-09-09T01:46:40.123Z", 1000000000123);
    try expectIso(allocator, "1969-12-31T23:59:59.999Z", -1);
}

test "Date.toISOString writes years outside 0 to 9999 in the expanded form and refuses an invalid time, as JavaScript does" {
    const allocator = std.testing.allocator;

    // Values from `new Date(ms).toISOString()` in Bun.
    try expectIso(allocator, "+010000-01-01T00:00:00.000Z", 253402300800000);
    try expectIso(allocator, "-000001-01-01T00:00:00.000Z", -62198755200000);
    try expectIso(allocator, "-000001-12-31T23:59:59.999Z", -62167219200001);
    try expectIso(allocator, "+275760-09-13T00:00:00.000Z", 8_640_000_000_000_000);
    try expectIso(allocator, "-271821-04-20T00:00:00.000Z", -8_640_000_000_000_000);

    // Past 8.64e15 milliseconds a Date is invalid, and toISOString throws a RangeError.
    try std.testing.expectError(error.Thrown, (timestamp_provider.Date{ .epochMilliseconds = 8_640_000_000_000_001 }).toISOString(allocator));
    try std.testing.expectEqualStrings("RangeError", utils.errors.lastErrorName());
    try std.testing.expectEqualStrings("Invalid Date", utils.errors.lastErrorMessage());
}

//
// Formats a time and checks it, freeing the formatted text.
//
fn expectIso(allocator: std.mem.Allocator, expected: []const u8, epoch_milliseconds: i64) !void {
    const actual = try (timestamp_provider.Date{ .epochMilliseconds = epoch_milliseconds }).toISOString(allocator);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "Date.toISOString allocates only the string it returns, for a year in range and out of range" {
    // std.testing.allocator fails the test on a leak, and on a free of anything but a whole allocation.
    const times = [_]i64{ 0, 1709251199999, 253402300800000, -62198755200000 };
    for (times) |epoch_milliseconds| {
        const iso = try (timestamp_provider.Date{ .epochMilliseconds = epoch_milliseconds }).toISOString(std.testing.allocator);
        std.testing.allocator.free(iso);
    }
}
