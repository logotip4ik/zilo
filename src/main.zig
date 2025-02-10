const std = @import("std");
const Editor = @import("./editor.zig");

const c = std.posix;

fn settermios(term: c.termios) void {
    c.tcsetattr(c.STDIN_FILENO, c.TCSA.FLUSH, term) catch {
        std.debug.print("failed setting new termios\n", .{});
        std.process.exit(1);
    };
}

fn gettermios() c.termios {
    return c.tcgetattr(c.STDIN_FILENO) catch {
        std.debug.print("failed reading termios\n", .{});
        std.process.exit(1);
    };
}

fn enableRawMode(term: c.termios) void {
    var raw = term;

    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false; // disable translation of ctrl+m to new line
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false; // disable ctrl+s/q

    raw.oflag.OPOST = false; // turn off translation of \n -> \r\n

    raw.cflag.CSIZE = .CS8;

    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false; // disable ctrl+v
    raw.lflag.ISIG = false;

    raw.cc[@intFromEnum(c.V.MIN)] = 0;
    raw.cc[@intFromEnum(c.V.TIME)] = 1;

    settermios(raw);
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const alloc = arena.allocator();
    defer arena.deinit();

    // var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    // const alloc = gpa.allocator();
    // defer _ = gpa.deinit();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    const origTerm = gettermios();
    enableRawMode(origTerm);
    defer {
        settermios(origTerm);
    }

    var editor = Editor.init(alloc);
    defer editor.deinit();

    if (args.len > 1) blk: {
        const file = std.fs.cwd().openFile(args[1], .{ .mode = .read_write }) catch {
            editor.setStatusMessage("can't open file'");
            break :blk;
        };

        try editor.openFile(file);
    }

    editor.setStatusMessage("CTRL+Q to exit");

    editor.loop();
}
