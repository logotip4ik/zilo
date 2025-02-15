const std = @import("std");
const constants = @import("./constants.zig");

const TAB_SIZE = constants.TAB_SIZE;

const Self = @This();

alloc: std.mem.Allocator,
chars: []u8,
/// this is true chars len, we will use chars.len as capacity
len: u16,

pub fn init(alloc: std.mem.Allocator, line: []const u8) !Self {
    if (line.len == 0) {
        return Self{
            .alloc = alloc,
            .chars = try alloc.alloc(u8, 16),
            .len = 0,
        };
    }

    const chars = try alloc.dupe(u8, line);

    return Self{
        .alloc = alloc,
        .chars = chars,
        .len = @intCast(chars.len),
    };
}

pub fn value(self: Self) []const u8 {
    return self.chars[0..self.len];
}

pub fn cxWithTabs(self: Self, cx: u16) u16 {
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

pub fn insert(self: *Self, at: u16, char: u8) !void {
    if (self.len + 1 > self.chars.len) {
        const new_size: u32 = @intFromFloat(@as(f32, @floatFromInt(self.chars.len)) * 1.5);
        self.chars = try self.alloc.realloc(self.chars, new_size);
    }

    if (at != self.len) {
        std.mem.copyBackwards(
            u8,
            self.chars[at + 1 .. self.len + 1],
            self.chars[at..self.len],
        );
    }

    self.chars[at] = char;
    self.len += 1;
}

pub fn remove(self: *Self, at: u16, times: u16) void {
    if (self.len == 0) {
        return;
    }

    if (at + times != self.len) {
        std.mem.copyForwards(
            u8,
            self.chars[at .. self.len - times],
            self.chars[at + times .. self.len],
        );
    }

    self.len -= times;
}

pub fn appendString(self: *Self, string: []const u8) !void {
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

pub fn insertString(self: *Self, at: u16, string: []const u8) !void {
    const required_size = self.len + string.len;
    if (required_size > self.chars.len) {
        var new_size: u32 = @intFromFloat(@as(f32, @floatFromInt(self.chars.len)) * 1.5);
        while (new_size < required_size) {
            new_size = @intFromFloat(@as(f32, @floatFromInt(new_size)) * 1.5);
        }
        self.chars = try self.alloc.realloc(self.chars, new_size);
    }

    if (self.len != 0) {
        const source = self.chars[at..self.len];
        const dest = self.chars[at + string.len .. self.len + string.len];
        std.mem.copyBackwards(u8, dest, source);
    }

    @memcpy(self.chars[at .. at + string.len], string);
    self.len += @intCast(string.len);
}

pub fn deinit(self: Self) void {
    self.alloc.free(self.chars);
}

test {
    const testing = std.testing;

    var row = try Self.init(testing.allocator, "co");
    defer row.deinit();

    try row.insert(1, 'r');
    try testing.expectEqualStrings("cro", row.value());

    try row.insert(3, 'p');
    try testing.expectEqualStrings("crop", row.value());

    row.remove(0, 1);
    try testing.expectEqualStrings("rop", row.value());

    row.remove(2, 1);
    try testing.expectEqualStrings("ro", row.value());

    try row.appendString("help");
    try testing.expectEqualStrings("rohelp", row.value());

    row.remove(2, 4);
    try testing.expectEqualStrings("ro", row.value());
}

test {
    const testing = std.testing;

    var row = try Self.init(testing.allocator, "co");
    defer row.deinit();

    try row.insertString(0, "something very long");
    try testing.expectEqualStrings("something very longco", row.value());

    try row.insertString(1, "help");
    try testing.expectEqualStrings("shelpomething very longco", row.value());

    try row.insertString(row.len, "help");
    try testing.expectEqualStrings("shelpomething very longcohelp", row.value());
}

test {
    const testing = std.testing;

    var row = try Self.init(testing.allocator, "");
    defer row.deinit();

    row.remove(0, 23);
    try testing.expectEqualStrings("", row.value());

    row.remove(1, 23);
    try testing.expectEqualStrings("", row.value());
}
