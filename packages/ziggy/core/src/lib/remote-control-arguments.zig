//
// Reads the address of `--remote-control <host:port>` from a native app's command line. The native app gives the address to the core
// as the configuration's remote_control. It is one file of the core that the Linux and Windows native apps import on its own,
// because they reach the rest of the core only through ziggy.h.
//

const std = @import("std");

//
// Returns the address after --remote-control on the command line, which starts with the program's name, or null when the command
// line has none. The text is the command line's own. Fails with RemoteControlAddressMissing when --remote-control is the last
// argument, and with RemoteControlGivenTwice when it is given more than once.
//
pub fn remoteControlAddress(command_line: []const [:0]const u8) !?[:0]const u8 {
    var address: ?[:0]const u8 = null;
    var index: usize = 1;
    while (index < command_line.len) : (index += 1) {
        if (!std.mem.eql(u8, command_line[index], "--remote-control")) {
            continue;
        }
        if (index + 1 >= command_line.len) {
            return error.RemoteControlAddressMissing;
        }
        if (address != null) {
            return error.RemoteControlGivenTwice;
        }
        address = command_line[index + 1];
        index += 1;
    }
    return address;
}
