//! Handlers for `View`, each a function with bound arguments that come before the player's.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const String = @import("wraith_ui").skry.String;
const ConstSlice = @import("wraith_ui").skry.ConstSlice;

pub const Press = Given("press", 1);
pub const Toggled = Given("toggle", 3);
pub const Slid = Given("slider", 4);
pub const Numbered = Given("number", 4);
pub const Typed = Given("field", 3);
pub const Finished = Given("field", 5);
pub const Searched = Given("search", 3);
pub const Chorded = Given("chord", 3);
pub const Picked = Given("choice", 4);
pub const Found = Given("find", 5);
pub const Offered = Given("find", 4);
pub const Taken = Given("finder", 7);

fn Given(comptime function: []const u8, comptime i: usize) type {
    return @typeInfo(@TypeOf(@field(Ui.View, function))).@"fn".param_types[i].?;
}

/// Each copies `args` into `a`, which must last as long as the build.
pub fn press(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Press {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args)) void {
            @call(.auto, func, b.*);
        }
    }.call);
}

pub fn toggled(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Toggled {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), on: bool) void {
            @call(.auto, func, b.* ++ .{on});
        }
    }.call);
}

pub fn slid(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Slid {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), to: f64) void {
            @call(.auto, func, b.* ++ .{to});
        }
    }.call);
}

pub fn numbered(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Numbered {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), to: f64) void {
            @call(.auto, func, b.* ++ .{to});
        }
    }.call);
}

pub fn typed(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Typed {
    return textual(Typed, a, func, args);
}

/// For when typing in a field is done.
pub fn finished(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Finished {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), escaped: bool) void {
            @call(.auto, func, b.* ++ .{escaped});
        }
    }.call);
}

pub fn chorded(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Chorded {
    return textual(Chorded, a, func, args);
}

pub fn searched(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Searched {
    return textual(Searched, a, func, args);
}

fn textual(comptime F: type, a: std.mem.Allocator, comptime func: anytype, args: anytype) !F {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), text: String) void {
            @call(.auto, func, b.* ++ .{@as([]const u8, text.slice())});
        }
    }.call);
}

pub fn picked(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Picked {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), at: u32) void {
            @call(.auto, func, b.* ++ .{at});
        }
    }.call);
}

/// Also for a `pick`.
pub fn found(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Found {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), to: i64) void {
            @call(.auto, func, b.* ++ .{to});
        }
    }.call);
}

/// One of a finder's rows.
pub fn taken(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Taken {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args), one: Ui.FinderPick) void {
            @call(.auto, func, b.* ++ .{one});
        }
    }.call);
}

/// `func` returns the options.
pub fn offered(a: std.mem.Allocator, comptime func: anytype, args: anytype) !Offered {
    return .init(try bound(a, args), struct {
        fn call(b: *const @TypeOf(args)) ConstSlice(Ui.Choice) {
            return .from(@as([]const Ui.Choice, @call(.auto, func, b.*)));
        }
    }.call);
}

fn bound(a: std.mem.Allocator, args: anytype) !*const @TypeOf(args) {
    const b = try a.create(@TypeOf(args));
    b.* = args;
    return b;
}
