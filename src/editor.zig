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
const TAB_SIZE = 8;

const ERow = struct {
    alloc: std.mem.Allocator,
    chars: []u8,

    pub fn init(alloc: std.mem.Allocator, line: []const u8) !ERow {
        const chars = try alloc.dupe(u8, line);

        return ERow{
            .alloc = alloc,
            .chars = chars,
        };
    }

    pub fn cxWithTabs(self: ERow, cx: u16) u16 {
        var rx: u16 = 0;

        for (0..cx) |i| {
            if (i > self.chars.len - 1) {
                return rx;
            }

            if (self.chars[i] == '\t') {
                rx += TAB_SIZE;
            } else {
                rx += 1;
            }
        }

        return rx;
    }

    pub fn deinit(self: ERow) void {
        self.alloc.free(self.chars);
    }
};

alloc: std.mem.Allocator,

cx: u16,
cy: u16,

rx: u16,

screen_cols: u16,
screen_rows: u16,

buffered: std.io.BufferedWriter(4096, @TypeOf(std.io.getStdOut().writer())),

rows: std.ArrayList(ERow),

row_offset: u16,
col_offset: u16,

fn withCtrlKey(comptime char: u8) u8 {
    return char & std.ascii.control_code.us;
}

fn withEscape(comptime bytes: []const u8) []const u8 {
    return std.fmt.comptimePrint("\x1b[{s}", .{bytes});
}

fn getCurrentRow(self: Self) ?ERow {
    if (self.cy >= self.rows.items.len) {
        return null;
    }

    return self.rows.items[self.cy];
}

pub fn moveCuror(self: *Self, dir: Dir) void {
    switch (dir) {
        .Up => blk: {
            if (self.cy == 0) {
                break :blk;
            }

            self.cy = @max(self.cy - 1, 0);
        },

        .Right => {
            if (self.getCurrentRow()) |row| {
                if (self.cx < row.chars.len) {
                    self.cx += 1;
                }
            }
        },

        .Down => {
            self.cy = @min(self.cy + 1, self.rows.items.len - 1);
        },

        .Left => blk: {
            if (self.cx == 0) {
                break :blk;
            }

            self.cx = @max(self.cx - 1, 0);
        },
    }

    if (self.getCurrentRow()) |row| {
        if (self.cx >= row.chars.len) {
            self.cx = @intCast(row.chars.len);
        }
    }
}

pub fn open(self: *Self, file: std.fs.File) !void {
    const contents = try file.readToEndAlloc(self.alloc, 64000);
    defer self.alloc.free(contents);

    const nlines = std.mem.count(u8, contents, "\n");

    try self.rows.ensureUnusedCapacity(nlines);

    var linesIter = std.mem.splitScalar(u8, contents, '\n');
    while (linesIter.next()) |line| {
        // skip adding last line to rows
        if (line.len == 0 and linesIter.peek() == null) {
            break;
        }

        const row = self.rows.addOneAssumeCapacity();

        row.* = try ERow.init(self.alloc, line);

        // we still want to show empty lines
        if (line.len > 1 and line[line.len - 1] == '\r') {
            row.chars.len -= 1;
        }
    }
}

const EditorKeys = enum(u16) {
    Up = 1000,
    Left,
    Right,
    Down,
    CtrlB,
    CtrlD,
    CtrlF,
    CtrlU,
};

const keyMap = .{
    .{ .seq = "\x1b[A", .translated = EditorKeys.Up },
    .{ .seq = "\x1b[B", .translated = EditorKeys.Down },
    .{ .seq = "\x1b[C", .translated = EditorKeys.Right },
    .{ .seq = "\x1b[D", .translated = EditorKeys.Left },
};

const shortcutsMap = .{
    .{ .shortcut = 2, .translated = EditorKeys.CtrlB },
    .{ .shortcut = 4, .translated = EditorKeys.CtrlD },
    .{ .shortcut = 6, .translated = EditorKeys.CtrlF },
    .{ .shortcut = 21, .translated = EditorKeys.CtrlU },
};

pub fn readKey() error{WouldBlock}!u16 {
    var buf: [3]u8 = undefined;

    while (true) {
        const nread = c.read(c.STDIN_FILENO, &buf) catch |err| switch (err) {
            error.WouldBlock => return error.WouldBlock,
            else => 0,
        };

        if (nread == 1) {
            inline for (shortcutsMap) |item| {
                if (buf[0] == item.shortcut) {
                    return @intFromEnum(item.translated);
                }
            }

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
        '0' => self.cx = 0,
        '$' => {
            if (self.getCurrentRow()) |row| {
                self.cx = @intCast(row.chars.len - 1);
            }
        },

        else => {},
    }

    if (std.meta.intToEnum(EditorKeys, char)) |key| {
        switch (key) {
            .Up => self.moveCuror(.Up),
            .Right => self.moveCuror(.Right),
            .Down => self.moveCuror(.Down),
            .Left => self.moveCuror(.Left),

            .CtrlD => {
                const halfTheScreen = self.screen_rows / 2;
                self.cy = @min(self.rows.items.len - 1, self.cy + halfTheScreen);
            },

            .CtrlU => {
                const halfTheScreen = self.screen_rows / 2;

                if (self.cy < halfTheScreen) {
                    self.cy = 0;
                } else {
                    self.cy = @max(0, self.cy - halfTheScreen);
                }
            },

            .CtrlF => {
                const twoThirds = self.screen_rows / 3 * 2;
                self.cy = @min(self.rows.items.len - 1, self.cy + twoThirds);
            },

            .CtrlB => {
                const twoThirds = self.screen_rows / 3 * 2;
                if (self.cy < twoThirds) {
                    self.cy = 0;
                } else {
                    self.cy = @max(0, self.cy - twoThirds);
                }
            },
        }
    } else |_| {}

    // std.debug.print("{d}\r\n", .{char});
    // return false;

    return true;
}

pub fn write(self: *Self, bytes: []const u8) void {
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

pub fn drawRows(self: *Self) void {
    var y: u8 = 0;

    const rows = self.rows.items;
    const writer = self.buffered.writer();

    while (y < self.screen_rows) : (y += 1) {
        const filerow = y + self.row_offset;

        if (filerow >= rows.len) {
            self.write("~");

            if (rows.len == 0 and y == self.screen_rows / 2) {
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
        } else {
            const row = rows[filerow].chars;
            const start = self.col_offset;
            const end = @min(row.len, self.screen_cols + self.col_offset);

            if (start < row.len) {
                const chars = row[start..end];
                for (chars) |char| {
                    if (char == '\t') {
                        writer.writeByteNTimes(' ', TAB_SIZE) catch unreachable;
                    } else {
                        writer.writeByte(char) catch unreachable;
                    }
                }
            }
        }

        self.write(withEscape("K"));

        self.write("\r\n");
    }
}

fn scroll(self: *Self) void {
    if (self.getCurrentRow()) |row| {
        self.rx = row.cxWithTabs(self.cx);
    } else {
        self.rx = 0;
    }

    if (self.cy < self.row_offset) {
        self.row_offset = self.cy;
    } else if (self.cy >= self.row_offset + self.screen_rows) {
        self.row_offset = self.cy - self.screen_rows + 1;
    }

    if (self.rx < self.col_offset) {
        self.col_offset = self.rx;
    } else if (self.rx >= self.col_offset + self.screen_cols) {
        self.col_offset = self.rx - self.screen_cols + 1;
    }
}

pub fn refreshScreen(self: *Self) void {
    self.scroll();

    self.write(withEscape("?25l"));
    self.write(withEscape("H"));

    self.drawRows();

    const writer = self.buffered.writer();
    writer.print(withEscape("{d};{d}H"), .{
        self.cy + 1 - self.row_offset,
        self.rx + 1 - self.col_offset,
    }) catch unreachable;

    self.write(withEscape("?25h"));
}

pub fn init(alloc: std.mem.Allocator) Self {
    var winsize: c.winsize = undefined;

    const winsize_res = std.os.linux.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, @intFromPtr(&winsize));
    if (winsize_res == -1 or winsize.ws_col == 0) {
        _ = c.write(c.STDOUT_FILENO, comptime withEscape("999C") ++ withEscape("999B")) catch unreachable;

        const position = getCursorPosition() catch .{ 2, 2 };

        winsize.ws_row = position[0];
        winsize.ws_col = position[1];
    }

    const stdout = std.io.getStdOut();
    const writer = stdout.writer();
    const buffered = std.io.bufferedWriter(writer);

    return Self{
        .screen_cols = winsize.ws_col,
        .screen_rows = winsize.ws_row - 1,
        .buffered = buffered,
        .cx = 0,
        .cy = 0,
        .rx = 0,
        .alloc = alloc,
        .rows = std.ArrayList(ERow).init(alloc),
        .row_offset = 0,
        .col_offset = 0,
    };
}

pub fn deinit(self: Self) void {
    for (self.rows.items) |item| {
        item.deinit();
    }

    self.rows.deinit();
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
