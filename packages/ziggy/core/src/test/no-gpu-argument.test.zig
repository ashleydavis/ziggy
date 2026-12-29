//
// Checks that --no-gpu is found on the app's command line wherever it is and however often it is given, and that the program's name
// and other options are never taken for it.
//

const std = @import("std");
const ziggy = @import("ziggy");

const hasNoGpuArgument = ziggy.no_gpu_argument.hasNoGpuArgument;

test "--no-gpu is found wherever it is" {
    try std.testing.expect(hasNoGpuArgument(&.{ "app", "--no-gpu" }));
    try std.testing.expect(hasNoGpuArgument(&.{ "app", "--no-gpu", "a.txt" }));
    try std.testing.expect(hasNoGpuArgument(&.{ "app", "--open", "a.txt", "--no-gpu" }));
}

test "--no-gpu given twice is found" {
    try std.testing.expect(hasNoGpuArgument(&.{ "app", "--no-gpu", "x", "--no-gpu" }));
}

test "a command line without --no-gpu does not have it" {
    try std.testing.expect(!hasNoGpuArgument(&.{}));
    try std.testing.expect(!hasNoGpuArgument(&.{"app"}));
    try std.testing.expect(!hasNoGpuArgument(&.{ "app", "--open", "a.txt" }));
}

test "an option that only starts or ends like --no-gpu is not it" {
    try std.testing.expect(!hasNoGpuArgument(&.{ "app", "--no-gpus", "--no-gp", "no-gpu" }));
}

test "the program's name is never taken as the option" {
    try std.testing.expect(!hasNoGpuArgument(&.{"--no-gpu"}));
}
