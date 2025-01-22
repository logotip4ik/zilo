const std = @import("std");
const build_options = @import("build_options");

const c = std.posix;
const Self = @This();
const Dir = enum {
    Up,
    Right,
    Down,
    Left,
};

cx: u16,
cy: u16,
screen_cols: u16,
screen_rows: u16,
buffered: std.io.BufferedWriter(4096, @TypeOf(std.io.getStdOut().writer())),

fn withCtrlKey(comptime char: u8) u8 {
    return char & std.ascii.control_code.us;
}

fn withEscape(comptime bytes: []const u8) []const u8 {
    return std.fmt.comptimePrint("\x1b[{s}", .{bytes});
}

pub fn moveCuror(self: *Self, dir: Dir) void {
    switch (dir) {
        .Up => {
            if (self.cy == 0) {
                return;
            }

            self.cy = @max(self.cy - 1, 0);
        },

        .Right => self.cx = @min(self.cx + 1, self.screen_cols - 1),
        .Down => self.cy = @min(self.cy + 1, self.screen_rows - 1),

        .Left => {
            if (self.cx == 0) {
                return;
            }

            self.cx = @max(self.cx - 1, 0);
        },
    }
}

const EditorKeys = enum(u16) {
    Up = 1000,
    Left,
    Right,
    Down,
};

const keyMap = .{
    .{ .seq = "\x1b[A", .translated = EditorKeys.Up },
    .{ .seq = "\x1b[B", .translated = EditorKeys.Down },
    .{ .seq = "\x1b[C", .translated = EditorKeys.Right },
    .{ .seq = "\x1b[D", .translated = EditorKeys.Left },
};

pub fn readKey() error{WouldBlock}!u16 {
    var buf: [3]u8 = undefined;

    while (true) {
        const nread = c.read(c.STDIN_FILENO, &buf) catch |err| switch (err) {
            error.WouldBlock => return error.WouldBlock,
            else => 0,
        };

        if (nread == 1) {
            return buf[0];
        } else if (nread != 0) {
            break;
        }
    }

    inline for (keyMap) |item| {
        if (std.mem.eql(u8, &buf, item.seq)) {
            return @intFromEnum(item.translated);
        }
    }

    return buf[0];
}

pub fn processKeypress(self: *Self) bool {
    const char = readKey() catch {
        std.debug.print("failed reading input with 'WouldBlock' error\r\n", .{});
        return false;
    };

    switch (char) {
        withCtrlKey('q') => {
            self.write(withEscape("2J"));
            self.write(withEscape("H"));
            self.buffered.flush() catch unreachable;
            return false;
        },

        'h' => self.moveCuror(.Left),
        'j' => self.moveCuror(.Down),
        'k' => self.moveCuror(.Up),
        'l' => self.moveCuror(.Right),

        else => {},
    }

    if (std.meta.intToEnum(EditorKeys, char)) |key| {
        switch (key) {
            .Up => self.moveCuror(.Up),
            .Right => self.moveCuror(.Right),
            .Down => self.moveCuror(.Down),
            .Left => self.moveCuror(.Left),
        }
    } else |_| {}

    return true;
}

pub fn write(self: *Self, comptime bytes: []const u8) void {
    _ = self.buffered.write(bytes) catch unreachable;
}

pub fn getCursorPosition() !struct { u16, u16 } {
    _ = c.write(c.STDOUT_FILENO, withEscape("6n")) catch unreachable;

    const stdout = std.io.getStdOut();
    _ = stdout.write("\r\n") catch unreachable;

    var buf: [32]u8 = undefined;
    const nread = c.read(c.STDIN_FILENO, &buf) catch return error.ReadingStdIn;

    if (buf[0] != std.ascii.control_code.esc or buf[1] != '[') {
        return error.InvalidEscapeSequence;
    }

    const seq = buf[2..nread]; // skip escape and `[`

    const sep_idx = std.mem.indexOfScalar(u8, seq, ';') orelse return error.InvalidEscapeSequence;
    const rows = std.fmt.parseUnsigned(
        u16,
        seq[0..sep_idx],
        10,
    ) catch return error.InvalidNumber;
    const cols = std.fmt.parseUnsigned(
        u16,
        seq[sep_idx + 1 .. seq.len - 1],
        10,
    ) catch return error.InvalidNumber;

    _ = readKey() catch {};

    return .{ rows, cols };
}

pub fn editorDrawRows(self: *Self) void {
    var i: u8 = 0;
    while (i < self.screen_rows) : (i += 1) {
        self.write("~");

        self.write(withEscape("K"));

        if (i == self.screen_rows / 2) {
            const welcomeMessage = std.fmt.comptimePrint("Zilo editor - {d}.{d}.{d}", .{
                build_options.version.major,
                build_options.version.minor,
                build_options.version.patch,
            });

            std.fmt.formatBuf(
                welcomeMessage,
                .{ .alignment = .center, .width = self.screen_cols - 1 },
                self.buffered.writer(),
            ) catch unreachable;
        }

        if (i != self.screen_rows - 1) {
            self.write("\r\n");
        }
    }
}

pub fn refreshScreen(self: *Self) void {
    self.write(withEscape("?25l"));
    self.write(withEscape("H"));

    self.editorDrawRows();

    const writer = self.buffered.writer();
    writer.print(withEscape("{d};{d}H"), .{ self.cy + 1, self.cx + 1 }) catch unreachable;

    self.write(withEscape("?25h"));
}

pub fn init() Self {
    var winsize: c.winsize = undefined;

    const winsize_res = std.os.linux.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, @intFromPtr(&winsize));
    if (winsize_res == -1 or winsize.ws_col == 0) {
        _ = c.write(c.STDOUT_FILENO, comptime withEscape("999C") ++ withEscape("999B")) catch unreachable;

        const position = getCursorPosition() catch .{ 1, 1 };

        winsize.ws_row = position[0];
        winsize.ws_col = position[1];
    }

    const stdout = std.io.getStdOut();
    const writer = stdout.writer();
    const buffered = std.io.bufferedWriter(writer);

    return Self{
        .screen_cols = winsize.ws_col,
        .screen_rows = winsize.ws_row,
        .buffered = buffered,
        .cx = 0,
        .cy = 0,
    };
}

pub fn loop(self: *Self) void {
    while (true) {
        self.refreshScreen();
        self.buffered.flush() catch unreachable;

        const shouldContinue = self.processKeypress();
        if (!shouldContinue) {
            break;
        }
    }
}
