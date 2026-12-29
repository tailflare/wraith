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
local ghost = O.ghost
assert(ghost:haunt(5) == 15 and ghost.hp == 15)
local place = ghost:where(2)
assert(place.x == 2 and place.y == 4 and place.z == 15)
assert(mob:heal(5) == 75 and mob.hp == 75 and nxt:heal(1) == 8 and mob.missing == nil)
local brute = O.brute
assert(brute:heal(5) == 25 and O.Brute.heal(brute, 5) == 30 and brute.hp == 30 and brute.rage == 3)
assert(O.Brute.addresses.heal() == O.Mob.addresses.heal() and O.Brute.nothing == nil)
local record = O.record
assert(record.id == 0x01020304 and record.scale == 1.5 and record.parts[2] == 2 and record.color == "blue" and record.last == 9)
record.id = 5
record.scale = 0.25
record.parts = { 7, 8 }
record.color = "green"
assert(record.id == 5 and record.scale == 0.25 and record.parts[1] == 7 and record.color == "green")
mob.hp = 70
local floats = O.lanes.floats
floats[1] = floats[1] + 0.5
O.lanes.floats = floats
assert(O.lanes.floats[1] == 1.5 and O.lanes.floats[4] == 4 and O.lanes.bits[1] == 0x3FC00000)
assert(O.Boss.instance == nil)
O.boss = mob
assert(O.Boss.instance.hp == 70)
O.boss = nil

-- Functions taken, and held past the call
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
    if limit == 5 then error({ error = "Missing", message = "five" }) end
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
raises("Missing: five", O.checked, shape, 5)
local ok, e = pcall(O.checked, shape, 5)
assert(not ok and e.error == "Missing" and e.message == "five", tostring(e))
assert(O.waited(shape, 4) == 8)
raises("Missing", O.waited, shape, 0)
assert(O.dropped() == 9)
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
ok, e = pcall(square.check, square, 11)
assert(not ok and e.error == "TooBig" and tostring(e):find("TooBig", 1, true), tostring(e))
do
    local s <close> = O.square(2)
    assert(s:side() == 2)
end
assert(square:side() == 0)
raises("expected a Example.Oracle.Shape", O.measure, wraith)

-- Coroutines: async calls in them yield, and their promises are awaited
local tasks = wraith:tasks()
local order = {}
local a = wraith:async(function(n)
    tasks:delay(20)
    order[#order + 1] = "a"
    return n, n * 2
end, 3)
local b = wraith:async(function()
    order[#order + 1] = "b"
    return "b"
end)
assert(tostring(a) == "Promise (pending)" and tostring(b) == "Promise (done)")
local x, y = a:await()
assert(x == 3 and y == 6 and b:await() == "b" and order[1] == "b" and order[2] == "a")
local failing = wraith:async(function()
    tasks:delay(1)
    error({ error = "Missing", message = "gone" })
end)
ok, e = pcall(failing.await, failing)
assert(not ok and e.error == "Missing", tostring(e))
local outer = wraith:async(function()
    return wraith:async(function()
        tasks:delay(1)
        return 7
    end):await() + 1
end)
assert(outer:await() == 8)
raises("call async with ':'", wraith.async, function() end)
-- What can wait in place yields too
local rested = wraith:async(function() return tasks:sleep(1000000) end)
assert(tostring(rested) == "Promise (pending)" and rested:await() == true)

print("oracle done")
