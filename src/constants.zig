pub const Dir = enum {
    Up,
    Right,
    Down,
    Left,
};

pub const State = enum {
    Normal,
    Insert,
    Command,
};

pub const TAB_SIZE = 8;
pub const QUIT_TIMES = 1;

pub const Command = enum {
    Write,
    Quit,
};
