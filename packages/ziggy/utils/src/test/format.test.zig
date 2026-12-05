const std = @import("std");
const utils = @import("utils");

test "formatFileSize formats zero bytes" {
    try expectFileSize(std.testing.allocator, "0 B", 0);
}

test "formatFileSize formats bytes, kilobytes and megabytes" {
    const allocator = std.testing.allocator;
    try expectFileSize(allocator, "1 B", 1);
    try expectFileSize(allocator, "1023 B", 1023);
    try expectFileSize(allocator, "1 KB", 1024);
    try expectFileSize(allocator, "1.5 KB", 1536);
    try expectFileSize(allocator, "1.21 KB", 1234);
    try expectFileSize(allocator, "1 MB", 1024 * 1024);
    try expectFileSize(allocator, "2.5 GB", 1024 * 1024 * 1024 * 5 / 2);
}

//
// The sizes list stops at TB, so a petabyte or more reads `sizes[5]`, which is undefined.
//
test "formatFileSize names the unit undefined from a petabyte up" {
    const allocator = std.testing.allocator;
    try expectFileSize(allocator, "1 undefined", 1024 * 1024 * 1024 * 1024 * 1024);
    try expectFileSize(allocator, "3 undefined", 3 * 1024 * 1024 * 1024 * 1024 * 1024);
}

test "formatFileSize keeps the unit of the size it divided, when rounding reaches the next one" {
    const allocator = std.testing.allocator;

    // A byte short of a terabyte divides to 1023.999..., which rounds to 1024, so the answer reads
    // "1024 GB" rather than the "1 TB" it is one byte short of.
    try expectFileSize(allocator, "1024 GB", 1024 * 1024 * 1024 * 1024 - 1);
}

test "numberToString writes integers as decimal text" {
    const allocator = std.testing.allocator;
    const zero = try utils.format.numberToString(allocator, @as(u32, 0));
    defer allocator.free(zero);
    try std.testing.expectEqualStrings("0", zero);
    const negative = try utils.format.numberToString(allocator, @as(i64, -1234567890123));
    defer allocator.free(negative);
    try std.testing.expectEqualStrings("-1234567890123", negative);
    const largest = try utils.format.numberToString(allocator, std.math.maxInt(u64));
    defer allocator.free(largest);
    try std.testing.expectEqualStrings("18446744073709551615", largest);
}

test "paddedNumberToString pads with zeros and never truncates" {
    const allocator = std.testing.allocator;
    const padded = try utils.format.paddedNumberToString(allocator, @as(u32, 7), 3);
    defer allocator.free(padded);
    try std.testing.expectEqualStrings("007", padded);
    const wide = try utils.format.paddedNumberToString(allocator, @as(u32, 12345), 3);
    defer allocator.free(wide);
    try std.testing.expectEqualStrings("12345", wide);
}

test "padStart pads on the left and leaves text that is already wide enough" {
    const allocator = std.testing.allocator;
    const padded = try utils.format.padStart(allocator, "42", 4, ' ');
    defer allocator.free(padded);
    try std.testing.expectEqualStrings("  42", padded);
    const wide = try utils.format.padStart(allocator, "12345", 4, ' ');
    defer allocator.free(wide);
    try std.testing.expectEqualStrings("12345", wide);
}

test "toFixed2 writes two decimals like JavaScript's toFixed(2)" {
    const allocator = std.testing.allocator;
    try expectToFixed2(allocator, "1.50", 1.5);
    try expectToFixed2(allocator, "0.00", 0);
    try expectToFixed2(allocator, "-2.35", -2.345);
    try expectToFixed2(allocator, "12.00", 11.999);
}

//
// Formats a file size and checks it, freeing the formatted text.
//
fn expectFileSize(allocator: std.mem.Allocator, expected: []const u8, size: u64) !void {
    const actual = try utils.format.formatFileSize(allocator, size);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

//
// Formats a number with two decimals and checks it, freeing the formatted text.
//
fn expectToFixed2(allocator: std.mem.Allocator, expected: []const u8, value: f64) !void {
    const actual = try utils.format.toFixed2(allocator, value);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}
