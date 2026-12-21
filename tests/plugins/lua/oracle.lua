-- Every kind of value both ways, and objects made and taken, against tests/plugins/oracle.zig
local O = Example.Oracle

local function raises(text, f, ...)
    local ok, why = pcall(f, ...)
    assert(not ok, "it didn't raise: " .. text)
    assert(tostring(why):find(text, 1, true), tostring(why))
end

-- Structs, defaults, bitfields, optionals and 64 bits
local p = O.echo({ id = 9, y = 1.5, flags = { on = true, level = 5 }, big = -1 })
assert(p.id == 9 and p.x == 3 and p.y == 1.5 and p.color == "green" and p.note == nil and p.big == -1)
assert(p.flags.on == true and p.flags.level == 5)
assert(O.echo({ id = 1, y = 0, flags = {}, note = "hi", color = "blue" }).note == "hi")
raises("needs its y", O.echo, { id = 1, flags = {} })
raises("Example.Oracle.Color has no pink", O.echo, { id = 1, y = 0, flags = {}, color = "pink" })
raises("echo's point", O.echo, 5)
raises("fit", O.echo, { id = -1, y = 0, flags = {} })

-- Lists, bytes and unions
assert(O.sum({ p, { id = 1, x = 4, y = 0, flags = {} } }) == 7 and O.sum({}) == 0)
assert(O.reversed("a\0b") == "b\0a")
assert(O.either({ whole = 4 }).whole == 4 and O.either({ text = "t" }).text == "t" and O.either("none") == "none")
raises("needs one of its members", O.either, {})

-- Constants, statics and views
assert(O.answer == 42 and #O.primes == 3 and O.primes[3] == 5)
assert(O.count == 5)
O.count = 6
assert(O.count == 6)
raises("isn't a static", function() O.answer = 1 end)
local mob = O.mob
assert(mob.hp == 100 and mob.at.x == 1 and mob.spots[2].y == 6 and mob.name == "boss" and mob.flags.level == 2)
mob.at.x = 8
mob.at = { y = 9 }
mob.flags = { on = false }
assert(mob.at.x == 8 and mob.at.y == 9 and mob.flags.on == false and mob.flags.level == 2)
local nxt = O.hurt(mob, 30)
assert(mob.hp == 70 and nxt == mob.next and nxt.hp == 7 and nxt.next == nil)
assert(O.Mob.at(O.addresses.mob()) == mob and O.Mob.size > 0 and O.Mob.name == "Example.Oracle.Mob")
assert(O.Mob.at(0) == nil and mob.nothing == nil)
raises("can't read 4 bytes", function() return O.Mob.at(16).hp end)

-- Functions taken, and kept past the call
assert(O.apply(function(n) return n * 2 end, 21) == 42)
assert(O.apply(function() error("no") end, 1) == 0)
local times = 0
assert(O.keep(function(n) times = times + n return 11 end) == 0)
collectgarbage()
assert(O.keep(nil) == 11 and times == 1 and O.keep(nil) == 0)

-- A trait in Lua, its errors by name, and its async function
local shape = { width = 2 }
function shape:area(scale) return self.width * scale end
function shape:name() return "lua shape" end
function shape:check(limit)
    if limit > 10 then error("TooBig: past ten") end
    if limit == 0 then error("whatever") end
    return limit + 1
end
function shape:later(n)
    wraith:tasks():delay(5)
    if n == 0 then error("Missing") end
    return n * 2
end
assert(O.measure(shape) == 4 and O.describe(shape) == "a lua shape")
assert(O.checked(shape, 3) == 4)
raises("TooBig: past ten", O.checked, shape, 11)
raises("Failed", O.checked, shape, 0)
assert(O.waited(shape, 4) == 8)
raises("Missing", O.waited, shape, 0)
assert(O.dropped() == 7)
-- It's itself again, through a class too
assert(O.same(shape) == shape and O.same(nil) == nil)
local derived = setmetatable({}, { __index = shape })
assert(O.describe(derived) == "a lua shape")

-- The oracle's, and where its base is wanted
local square = O.square(3)
assert(square:side() == 3 and square:area(2) == 18 and square:name() == "square")
raises("TooBig", function() square:check(11) end)
raises("call side with ':'", function() square.side() end)
assert(O.same(square):area(1) == 9)
assert(O.measure(square) == 18)
raises("expected a Example.Oracle.Shape", O.measure, wraith)

print("oracle done")
