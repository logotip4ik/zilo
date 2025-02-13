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
const State = enum {
    Normal,
    Insert,
};
const TAB_SIZE = 8;
const QUIT_TIMES = 1;

const ERow = struct {
    alloc: std.mem.Allocator,
    chars: []u8,
    /// this is true chars len, we will use chars.len as capacity
    len: u16,

    pub fn init(alloc: std.mem.Allocator, line: []const u8) !ERow {
        if (line.len == 0) {
            return ERow{
                .alloc = alloc,
                .chars = try alloc.alloc(u8, 16),
                .len = 0,
            };
        }

        const chars = try alloc.dupe(u8, line);

        return ERow{
            .alloc = alloc,
            .chars = chars,
            .len = @intCast(chars.len),
        };
    }

    pub fn value(self: ERow) []const u8 {
        return self.chars[0..self.len];
    }

    pub fn cxWithTabs(self: ERow, cx: u16) u16 {
        var rx: u16 = 0;

        for (0..cx) |i| {
            if (i >= self.len) {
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

    pub fn insert(self: *ERow, at: u16, char: u8) !void {
        if (self.len + 1 > self.chars.len) {
            const new_size: u32 = @intFromFloat(@as(f32, @floatFromInt(self.chars.len)) * 1.5);
            self.chars = try self.alloc.realloc(self.chars, new_size);
        }

        if (at != self.len) {
            std.mem.copyBackwards(u8, self.chars[at + 1 .. self.len + 1], self.chars[at..self.len]);
        }

        self.chars[at] = char;
        self.len += 1;
    }

    pub fn remove(self: *ERow, at: u16) void {
        std.mem.copyForwards(u8, self.chars[at .. self.len - 1], self.chars[at + 1 .. self.len]);
        self.len -= 1;
    }

    pub fn appendString(self: *ERow, string: []const u8) !void {
        const required_size = self.len + string.len;
        if (required_size > self.chars.len) {
            var new_size: u32 = @intFromFloat(@as(f32, @floatFromInt(self.chars.len)) * 1.5);
            while (new_size < required_size) {
                new_size = @intFromFloat(@as(f32, @floatFromInt(new_size)) * 1.5);
            }
            self.chars = try self.alloc.realloc(self.chars, new_size);
        }

        @memcpy(self.chars[self.len .. self.len + string.len], string);
        self.len += @intCast(string.len);
    }

    pub fn deinit(self: ERow) void {
        self.alloc.free(self.chars);
    }
};

test {
    const testing = std.testing;

    var row = try ERow.init(testing.allocator, "co");
    defer row.deinit();

    try row.insert(1, 'r');
    try testing.expectEqualStrings("cro", row.value());

    try row.insert(3, 'p');
    try testing.expectEqualStrings("crop", row.value());

    row.remove(0);
    try testing.expectEqualStrings("rop", row.value());

    row.remove(2);
    try testing.expectEqualStrings("ro", row.value());

    try row.appendString("help");
    try testing.expectEqualStrings("rohelp", row.value());
}

alloc: std.mem.Allocator,
mode: State,

cx: u16,
cy: u16,

rx: u16,

screen_cols: u16,
screen_rows: u16,

buffered: std.io.BufferedWriter(4096, @TypeOf(std.io.getStdOut().writer())),

rows: std.ArrayList(ERow),

row_offset: u16,
col_offset: u16,

status_message: []const u8,
can_clear_status: bool,

file_handle: ?std.fs.File,
// filename: []const u8,

dirty: u8,
quit_times: u8,

var status_message_buf: [128]u8 = undefined;

fn withCtrlKey(comptime char: u8) u8 {
    return char & std.ascii.control_code.us;
}

fn withEscape(comptime bytes: []const u8) []const u8 {
    return std.fmt.comptimePrint("\x1b[{s}", .{bytes});
}

fn getCurrentRow(self: Self) ?*ERow {
    if (self.cy >= self.rows.items.len) {
        return null;
    }

    return &self.rows.items[self.cy];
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
                if (self.cx < row.len) {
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
}

/// caller owns the memory
pub fn rowsToString(alloc: std.mem.Allocator, rows: []const ERow) ![]const u8 {
    var total_len: u16 = 0;
    for (rows) |row| {
        total_len += row.len + 2;
    }

    const buf = try alloc.alloc(u8, total_len);
    var wrote: u16 = 0;

    for (rows) |row| {
        const end = wrote + row.len;
        @memcpy(buf[wrote..end], row.value());
        buf[end] = '\r';
        buf[end + 1] = '\n';
        wrote = end + 2;
    }

    return buf;
}

test "rowsToString" {
    const testing = std.testing;

    const rows = [_]ERow{
        try ERow.init(testing.allocator, "help"),
        try ERow.init(testing.allocator, "me"),
    };
    defer {
        for (rows) |row| {
            row.deinit();
        }
    }

    const string = try rowsToString(testing.allocator, &rows);
    defer testing.allocator.free(string);

    try testing.expectEqualStrings("help\r\nme\r\n", string);
}

pub fn openFile(self: *Self, file: std.fs.File) !void {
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
        const lineEnd = if (line.len > 1 and line[line.len - 1] == '\r') line.len - 1 else line.len;

        row.* = try ERow.init(self.alloc, line[0..lineEnd]);
    }

    self.file_handle = file;
}

pub fn saveFile(self: *Self) void {
    if (self.file_handle) |file| {
        self.setStatusMessage("saving file...");

        const new_contents = rowsToString(self.alloc, self.rows.items) catch {
            self.setStatusMessage("can't save file'");
            return;
        };
        defer self.alloc.free(new_contents);

        file.seekTo(0) catch {
            self.setStatusMessage("unable to seek to the start of the file");
            return;
        };

        file.setEndPos(new_contents.len) catch {
            self.setStatusMessage("unable to shrink file to new contents size");
            return;
        };

        file.writeAll(new_contents) catch {
            self.setStatusMessage("can't write contents to file'");
            return;
        };

        const string = std.fmt.bufPrint(
            &status_message_buf,
            "{d} bytes writen to file",
            .{new_contents.len},
        ) catch unreachable;
        self.setStatusMessage(string);

        self.dirty = 0;
    }
}

const EditorKeys = enum(u16) {
    Up = 1000,
    Left,
    Right,
    Down,
    Backspace,
    Escape,
};

const keyMap = .{
    .{ .seq = "\x1b[A", .translated = EditorKeys.Up },
    .{ .seq = "\x1b[B", .translated = EditorKeys.Down },
    .{ .seq = "\x1b[C", .translated = EditorKeys.Right },
    .{ .seq = "\x1b[D", .translated = EditorKeys.Left },
};

const shortcutsMap = .{
    .{ .shortcut = 127, .translated = EditorKeys.Backspace },
    .{ .shortcut = 27, .translated = EditorKeys.Escape },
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

fn setMode(self: *Self, comptime mode: State) void {
    self.mode = mode;
    self.setStatusMessage(std.fmt.comptimePrint("-- {s} --", .{@tagName(mode)}));
}

pub fn processKeypress(self: *Self) bool {
    const char = readKey() catch {
        std.debug.print("failed reading input with 'WouldBlock' error\r\n", .{});
        return false;
    };

    if (self.mode == .Insert) {
        if (std.meta.intToEnum(EditorKeys, char)) |key| {
            switch (key) {
                .Up => self.moveCuror(.Up),
                .Right => self.moveCuror(.Right),
                .Down => self.moveCuror(.Down),
                .Left => self.moveCuror(.Left),
                .Escape => self.setMode(.Normal),
                .Backspace => self.removeChar(),
            }
        } else |_| {
            switch (char) {
                withCtrlKey('c') => self.setMode(.Normal),
                withCtrlKey('h') => self.removeChar(),
                else => blk: {
                    if (char > std.math.maxInt(u8) or !std.ascii.isPrint(@intCast(char))) {
                        break :blk;
                    }

                    self.insertChar(@intCast(char));
                },
            }
        }

        return true;
    }

    switch (char) {
        withCtrlKey('q') => {
            if (self.dirty == 0 or self.quit_times >= QUIT_TIMES) {
                self.write(withEscape("2J"));
                self.write(withEscape("H"));
                self.buffered.flush() catch unreachable;
                return false;
            } else {
                self.quit_times += 1;
                self.setStatusMessage("You have unsaved changes. To exit press CTRL+Q once again.");
                return true;
            }
        },

        withCtrlKey('d') => {
            const halfTheScreen = self.screen_rows / 2;
            self.cy = @min(self.rows.items.len - 1, self.cy + halfTheScreen);
        },

        withCtrlKey('u') => {
            const halfTheScreen = self.screen_rows / 2;

            if (self.cy < halfTheScreen) {
                self.cy = 0;
            } else {
                self.cy = @max(0, self.cy - halfTheScreen);
            }
        },

        withCtrlKey('f') => {
            const twoThirds = self.screen_rows / 3 * 2;
            self.cy = @min(self.rows.items.len - 1, self.cy + twoThirds);
        },

        withCtrlKey('b') => {
            const twoThirds = self.screen_rows / 3 * 2;
            if (self.cy < twoThirds) {
                self.cy = 0;
            } else {
                self.cy = @max(0, self.cy - twoThirds);
            }
        },

        withCtrlKey('s') => self.saveFile(),

        'i' => self.setMode(.Insert),
        'h' => self.moveCuror(.Left),
        'j' => self.moveCuror(.Down),
        'k' => self.moveCuror(.Up),
        'l' => self.moveCuror(.Right),
        '0' => self.cx = 0,
        'A' => {
            if (self.getCurrentRow()) |row| {
                self.cx = @intCast(row.len);
                self.setMode(.Insert);
            }
        },
        '$' => {
            if (self.getCurrentRow()) |row| {
                self.cx = @intCast(row.len - 1);
            }
        },
        '\r' => {
            const nextRowIdx = self.cy + 1;
            if (nextRowIdx < self.rows.items.len) {
                self.cy += 1;
            }
        },
        else => {},
    }

    self.quit_times = 0;

    if (std.meta.intToEnum(EditorKeys, char)) |key| {
        switch (key) {
            else => {},
        }
    } else |_| {}

    return true;

    // std.debug.print("{d}\r\n", .{char});
    // return false;
}

fn insertChar(self: *Self, char: u8) void {
    if (self.getCurrentRow()) |row| {
        row.insert(
            @min(self.cx, row.len),
            char,
        ) catch @panic("can't insert char");
    } else {
        const row = self.rows.addOne() catch @panic("out of memory");

        row.* = ERow.init(self.alloc, "") catch @panic("can't create ERow");

        row.insert(self.cx, char) catch @panic("can't insert char");
    }

    self.cx += 1;
    self.dirty += 1;
}

fn removeChar(self: *Self) void {
    if (self.cy == 0 and self.cx == 0) {
        return;
    }

    if (self.cx != 0) {
        const row = self.getCurrentRow() orelse return;

        self.cx -= 1;
        row.remove(self.cx);
    } else {
        const row = self.rows.orderedRemove(self.cy);

        const lineAbove = &self.rows.items[self.cy - 1];

        self.cx = lineAbove.len;
        self.cy -= 1;

        lineAbove.appendString(row.value()) catch @panic("can't append strings anymore'");
        row.deinit();
    }

    self.dirty += 1;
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
            const row = rows[filerow].value();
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

fn drawStatusBar(self: *Self) void {
    const max_line_len = 24;

    const writer = self.buffered.writer();

    if (self.status_message.len > 0) {
        self.write(self.status_message);
    }

    var line_buf: [max_line_len]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{d}:{d}", .{
        self.cy + 1,
        self.rows.items.len,
    }) catch @panic("needs bigger buffer to display line length");

    var width = self.screen_cols - self.status_message.len;
    if (width > max_line_len) {
        width -= max_line_len;
    }

    std.fmt.formatBuf(line, .{
        .alignment = .right,
        .fill = ' ',
        .width = width,
    }, writer) catch unreachable;

    if (self.dirty != 0) {
        // include space before to separate from lines
        _ = writer.write(" (modified)") catch unreachable;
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
    self.drawStatusBar();

    const writer = self.buffered.writer();
    writer.print(withEscape("{d};{d}H"), .{
        self.cy + 1 - self.row_offset,
        self.rx + 1 - self.col_offset,
    }) catch unreachable;

    self.write(withEscape("?25h"));
}

pub fn setStatusMessage(self: *Self, message: []const u8) void {
    self.status_message = message;
    self.can_clear_status = false;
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
        .alloc = alloc,
        .mode = .Normal,

        .screen_cols = winsize.ws_col,
        .screen_rows = winsize.ws_row - 1,

        .buffered = buffered,

        .cx = 0,
        .cy = 0,
        .rx = 0,

        .row_offset = 0,
        .col_offset = 0,

        .rows = std.ArrayList(ERow).init(alloc),

        .status_message = "",
        .can_clear_status = true,

        .file_handle = null,

        .dirty = 0,
        .quit_times = 0,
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

    if (self.file_handle) |file| {
        file.close();
    }
}
