//! State in the scene from a plugin's own code, in script languages.

const std = @import("std");
const testing = std.testing;
const Harness = @import("tests_plugins.zig").Harness;
const History = @import("history/History.zig");
const Scene = @import("scene/Scene.zig");

const rain_lua =
    \\local game = Wraith.game_entity
    \\local scene = wraith:scene()
    \\local weather = scene:components(Example.Weather)
    \\local seen = scene:view()
    \\if weather:read(seen, game) then error('there is some') end
    \\seen:drop()
    \\applied = weather:apply(function(entity, w) print(w and 'rain ' .. tostring(w.rain) or 'none') end)
    \\weather:set(game, { rain = true })
    \\seen = scene:view()
    \\print('has ' .. tostring(weather:read(seen, game).rain))
    \\seen:drop()
;

const rain_js =
    \\const game = Wraith.game_entity;
    \\const scene = wraith.scene();
    \\const weather = scene.components(Example.Weather);
    \\let seen = scene.view();
    \\if (weather.read(seen, game)) throw new Error('there is some');
    \\seen.drop();
    \\let applied = weather.apply((entity, w) => { print(w ? `rain ${w.rain}` : 'none'); });
    \\weather.set(game, { rain: true });
    \\seen = scene.view();
    \\print(`has ${weather.read(seen, game).rain}`);
    \\seen.drop();
;

test "a plugin's script sets state and applies it, and hears it's gone before it stops" {
    inline for (.{ "lua", "js" }, .{ "main.lua", "main.js" }, .{ rain_lua, rain_js }) |runner, name, script| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const folder = try h.folder("rains", "example.rains", try std.fmt.allocPrint(h.arena.allocator(), "title: \"Rains\", scripts: {{ \"{s}\" }}", .{name}), null);
        try h.write("rains", "weather.skry",
            \\namespace Example;
            \\use Wraith;
            \\[Component(state)] struct Weather { rain: bool }
        );
        try h.write("rains", name, script);
        try h.plugins.read(testing.io, folder, .{});
        try h.plugins.read(testing.io, try h.shipped(runner, @field(@import("test_plugins"), runner)), .{ .source = .builtin });
        try h.plugins.start();
        h.plugins.idle();
        try h.heard("has true");
        try h.heard("rain true");
        var by: History.Pending = .{ .a = h.history.a };
        defer by.deinit();
        try h.scene.edit(Scene.game, "Example.Weather", "rain", .of(.{ .toggle = false }), &by);
        try h.heard("rain false");
        h.plugins.stop();
        h.plugins.idle();
        try h.heard("none");
    }
}
