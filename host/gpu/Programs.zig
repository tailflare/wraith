//! The game's shaders for an API that sets each by itself, until they're freed.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Program = @import("Program.zig");
const Shaders = @import("Shaders.zig");
const W = @import("wraith").Wraith;

/// Each is an `Of`, a COM interface or a `u64` handle. `Holder` is `Noticed` or `Released`.
pub fn Programs(comptime Of: type, comptime Holder: fn (type, type) type) type {
    return struct {
        const Self = @This();
        const Object = if (Of == u64) u64 else *Of;

        shaders: Shaders,
        made: Made,

        /// Frames shown.
        frame: os.atomic.Value(u32) = .init(1),

        const Made = Holder(Of, Shader);

        const Shader = struct {
            it: Program,
            stage: Program.Stage,

            pub fn placed(s: *Shader, _: anytype) void {
                s.it.stages = (&s.stage)[0..1];
            }

            pub fn gone(s: *Shader, _: anytype) void {
                if (s.stage.code) |c| c.drop();
            }
        };

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .shaders = .{ .a = a }, .made = .{ .a = a } };
        }

        /// False if a notice never came off.
        pub fn close(p: *Self) bool {
            p.made.forget();
            if (!p.made.deinit("shaders")) return false;
            p.shaders.deinit();
            return true;
        }

        fn handleOf(object: Object) if (Of == u64) u64 else usize {
            return if (Of == u64) object else @intFromPtr(object);
        }

        pub fn add(p: *Self, object: Object, stage: W.ShaderStage, code: ?[]const u8) error{OutOfMemory}!void {
            const its = if (code) |bytes| try p.shaders.take(bytes) else null;
            try p.made.add(object, .{ .it = .{ .handle = handleOf(object) }, .stage = .{ .stage = stage, .code = its } });
        }

        /// `object`'s, noting one made before Wraith came. Good for as long as the caller has it.
        pub fn see(p: *Self, object: Object, stage: W.ShaderStage) ?*Program {
            if (p.made.find(handleOf(object))) |s| return &s.it;
            p.add(object, stage, null) catch return null;
            return &(p.made.find(handleOf(object)) orelse return null).it;
        }

        /// One draw had these.
        pub fn drew(p: *Self, all: []const ?*Program) void {
            const frame = p.frame.load(.monotonic);
            for (all) |one| if (one) |x| {
                x.used(frame);
                _ = x.draws.fetchAdd(1, .monotonic);
            };
        }

        /// The game's frame is over.
        pub fn endFrame(p: *Self) void {
            _ = p.frame.fetchAdd(1, .monotonic);
            if (!root.counting.load(.monotonic)) return;
            p.made.lock.lockShared();
            defer p.made.lock.unlockShared();
            Program.endFrames(&p.made.all);
        }

        /// In `a`. Any thread.
        pub fn list(p: *Self, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
            p.made.lock.lockShared();
            defer p.made.lock.unlockShared();
            return Program.listAll(&p.made.all, a, p.frame.load(.monotonic));
        }
    };
}
