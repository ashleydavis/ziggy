//
// Checks how a native app reads --remote-control from its command line: the address after the option is returned wherever the option
// is, and a missing address and an option given twice are errors.
//

const std = @import("std");
const ziggy = @import("ziggy");

const remoteControlAddress = ziggy.remote_control_arguments.remoteControlAddress;

test "the address after --remote-control is returned" {
    const address = try remoteControlAddress(&.{ "app", "--open", "a.txt", "--remote-control", "127.0.0.1:4001", "-geometry=800x600" });
    try std.testing.expectEqualStrings("127.0.0.1:4001", address.?);
}

test "a command line without --remote-control has no address" {
    try std.testing.expect(try remoteControlAddress(&.{ "app", "--open", "a.txt" }) == null);
    try std.testing.expect(try remoteControlAddress(&.{}) == null);
}

test "--remote-control with no address after it is an error" {
    try std.testing.expectError(error.RemoteControlAddressMissing, remoteControlAddress(&.{ "app", "--remote-control" }));
}

test "--remote-control given twice is an error" {
    try std.testing.expectError(error.RemoteControlGivenTwice, remoteControlAddress(&.{ "app", "--remote-control", "127.0.0.1:1", "--remote-control", "127.0.0.1:2" }));
}

test "the program's name is never taken as the option" {
    try std.testing.expect(try remoteControlAddress(&.{"--remote-control"}) == null);
}
