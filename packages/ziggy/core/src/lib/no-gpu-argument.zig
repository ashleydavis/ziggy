//
// Looks for `--no-gpu` on a native app's command line. The Linux and Windows native apps import this file on its own, because they
// reach the rest of the core only through ziggy.h.
//

const std = @import("std");

//
// Returns whether the command line, which starts with the program's name, has --no-gpu, so the native app knows to make the web
// view draw without the graphics card. The app receives the option with the rest of its arguments.
//
pub fn hasNoGpuArgument(command_line: []const [:0]const u8) bool {
    for (command_line, 0..) |argument, index| {
        if (index > 0 and std.mem.eql(u8, argument, "--no-gpu")) {
            return true;
        }
    }
    return false;
}
