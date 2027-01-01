-- The game's C#, against tests/fakes/csharp.zig and tests/fakes/clr
local C = CSharp

local function raises(text, f, ...)
    local ok, why = pcall(f, ...)
    assert(not ok, "it didn't raise: " .. text)
    assert(tostring(why):find(text, 1, true), tostring(why))
end

local function named(list, name)
    for _, x in ipairs(list) do if x.name == name then return x end end
    error("there's no " .. name)
end

local managed, tasks = wraith:managed(), wraith:tasks()
raises("NotRunning", C.spawn, 5)
print("waiting for C#")
while #managed:all() == 0 do tasks:delay(10) end
local game = managed:all()[1]
local info = game:info()
local kind = info.kind
local real = kind == "coreclr"
local labels = { mono = "^Unity Mono$", il2cpp = "^Unity IL2CPP$", coreclr = "^%.NET 1%d%.%d+%.%d+$" }
assert(info.label:find(labels[kind]) and info.game)

assert(table.concat(game:images(), " "):find("Assembly-CSharp.dll", 1, true))
local classes = game:classes("assembly-csharp")
assert(named(classes, "Game.Boss").parent == "Game.Player" and named(classes, "Game.Kind").shape == "enumeration")
assert(named(classes, "Game.Player.Stats").image == "Assembly-CSharp.dll")
raises("can't find Other", game.classes, game, "Other")
assert(game:find("Game.Spot").shape == "value" and game:find("Game.Player.Stats").parent == "System.Object")
raises("no class Game.Nobody", game.find, game, "Game.Nobody")
local fields = game:fields("Game.Player")
assert(named(fields, "health").offset == game:find("System.Object").size and named(fields, "health").type == "System.Int32")
assert(named(fields, "count").offset == nil and named(fields, "Most").value == 100)
assert(named(game:fields("Game.Kind"), "Flyer").value == 2)
local spawn = named(game:methods("Game.Player"), "Spawn")
assert(spawn.isStatic and spawn.type == "Game.Player" and spawn.params[1].name == "health" and spawn.params[1].type == "System.Int32")

if real then
    assert(C.shelved() == "Player[]" and game:invoke("Game.Shelf<Game.Shelf<System.Int32>>:Holds", {}).text == "Shelf`1")
    assert(game:find("Game.Shelf<Game.Player>").name == "Game.Shelf`1")
    raises("no class Game.Nobody", game.find, game, "Game.Shelf<Game.Nobody>")
elseif kind == "il2cpp" then
    raises("only has code", game.find, game, "Game.Shelf<Game.Player>")
end

-- As types, alike with Skry's
local types = wraith:types()
while not pcall(types.list, types, kind) do tasks:delay(10) end
local sources = types:sources()
assert(sources[1].info.id == "example.script" and sources[1].info.title == "Example" and sources[1].info.origin == "plugin")
assert(sources[#sources - 1].info.id == "wraith" and sources[#sources].info.title == info.label and sources[#sources].info.origin == "runtime")
assert(named(types:list(kind), "Game.Player").kind == "object" and named(types:list(kind), "Game.Player.Stats").file == "Assembly-CSharp.dll")
assert(named(types:list("example.script"), "CSharp.Player").size == game:find("System.Object").size + 8)
assert(named(types:list("wraith"), "Wraith.Types").kind == "trait")
raises("no source named other", types.list, types, "other")

local outline = types:outline(kind, "Game.Player")
assert(outline.kind == "object" and outline.base == "" and outline.size == game:find("Game.Player").size)
local word = game:find("System.Object").size / 2
local row = named(outline.rows, "health")
assert(row.kind == "field" and row.type == "int" and row.offset == 2 * word and row.size == 4 and row.holds == "signed")
row = named(outline.rows, "name")
assert(row.type == "string" and row.holds == "character" and row.items.pointed and row.items.count.behind == (real and 1 or 2) * word and row.items.first == row.items.count.behind + 4)
row = named(outline.rows, "rivals")
assert(row.type == "Game.Player[]" and row.opens == "Game.Player" and row.pointer and row.items.stride == word and row.items.count.behind == (real and 1 or 3) * word and row.items.first == row.items.count.behind + word)
row = named(outline.rows, "kind")
assert(row.opens == "Game.Kind" and row.holds == "signed" and row.size == 4)
row = named(outline.rows, "at")
assert(row.opens == "Game.Spot" and row.holds == "structure" and row.size == 8 and not row.pointer)
assert(named(outline.rows, "Most").value == 100 and named(outline.rows, "Spawn").type == "(health: int) Game.Player")
row = named(outline.rows, "count")
assert(row.kind == "variable" and types:address(kind, row.fullName) == C.addresses.count())
assert(#types:outline(kind, row.fullName).rows == 1)
assert(types:outline(kind, "Game.Boss").base == "Game.Player" and types:outline(kind, "Game.Kind").rows[2].value == 2)
assert(types:outline(kind, "Game.Spot").size == 8 and types:outline(kind, "Game.Spot").rows[2].offset == 4)
raises("no class Game.Nobody", types.outline, types, kind, "Game.Nobody")

-- With no kind given, finds the one that has it
assert(types:outline("", "CSharp.Kind").rows[2].value == 2 and types:outline("", "Game.Kind").file == "Assembly-CSharp.dll")
assert(types:address("example.script", "CSharp.count") == C.addresses.count())
raises("has no address", types.address, types, "example.script", "CSharp.Player")
raises("no type with that name", types.outline, types, "", "Game.Nobody")

assert(C.count == 3 and C.kills == 7 and C.deltaTime() == 0.25)
C.count = 4
assert(C.count == 4 and wraith:addresses():find("Game.Player:count", {}) == C.addresses.count())
raises("abstract", game.address, game, "Game.Thing:Think")
raises("a const", game.address, game, "Game.Player:Most")
raises("isn't static", game.address, game, "Game.Player:health")
assert(game:address("UnityEngine.Time::setLayer") ~= 0)
if kind == "il2cpp" then
    assert(game:address("UnityEngine.Time::get_timeScale") ~= 0)
else
    raises("no get_timeScale", game.address, game, "UnityEngine.Time::get_timeScale")
end
raises("isn't extern", game.address, game, "Game.Player::Spawn")
raises("takes (System.Int32)", game.address, game, "Game.Player:Heal(System.Int32)")

local player = C.spawn(50)
assert(player.health == 50 and C.heal(player, 2.5) == 52 and C.healBy(player, 8, "a potion") == "a potion")
assert(player.health == 60 and C.twice(player) == 120 and C.name(player) == nil)
assert(C.name(C.named("Example")) == "Example")
local boss = C.boss()
assert(boss.health == 1000 and C.name(boss) == "the boss" and C.twice(boss) == 2000)
raises("Threw: System.Exception: out of mana", C.fail, player)
raises("no object at", C.heal, 64, 1)
raises("no Game.Player:Dance", game.invoke, game, "Game.Player:Dance", {})
assert(C.dance() == 0)

local at = game:invoke("Game.Player:Spawn", { { integer = 9 } }).object
assert(game:classOf(at) == "Game.Player" and game:get(at, "health").integer == 9)
game:set(at, "speed", { number = 1.5 })
game:set(at, "name", { text = "héllo" })
game:set(at, "kind", { integer = 2 })
assert(game:get(at, "speed").number == 1.5 and game:get(at, "name").text == "héllo" and game:get(at, "kind").integer == 2)
raises("Unsupported", game.set, game, at, "health", { text = "lots" })
raises("no mana", game.get, game, at, "mana")
raises("no object at", game.classOf, game, 4096)
raises("no string", game.textOf, game, at)

assert(game:getStatic("Game.Player:Most").integer == 100 and game:getStatic("Game.Player:first") == "none")
game:setStatic("Game.Player:first", { object = at })
game:setStatic("Game.Player:count", { integer = 12 })
assert(game:getStatic("Game.Player:first").object == at and C.count == 12)
raises("is a const", game.setStatic, game, "Game.Player:Most", { integer = 1 })

-- A struct goes by address, or boxed as a method returns it
wraith:memory():writeF32(game:get(at, "at").object, 3)
local old = game:invoke("Game.Player:Move", { { object = at }, { object = game:get(at, "at").object } })
assert(game:classOf(old.object) == "Game.Spot" and game:invoke("Game.Spot:Sum", { old }).number == 3)
assert(game:invoke("Game.Spot:Sum", { game:get(at, "at") }).number == 3)
game:invoke("Game.Player:Move", { { object = at }, old })

assert(C.loot({ name = "gems", kind = "flyer", to = { x = 1, y = 2 }, counts = { 1, 1 } }) == "gems 2 2 2" and C.join({ "a", "b" }) == "a b")

-- Types and the game's GC handles, as engines take them
assert(game:classOf(game:typeObject("Game.Player")) == "System.RuntimeType")
assert(game:classOfType(game:typeHandle("Game.Player")) == "Game.Player")
raises("no class Game.Nobody", game.typeHandle, game, "Game.Nobody")
raises("no type at", game.classOfType, game, 0)
assert(game:callNative(game:address("UnityEngine.Time::get_frameCount")) == 12)
raises("no function", game.callNative, game, 0)
local handle = game:invoke("Game.Player:Handle", { { object = at } }).integer
assert(game:gcHandleTarget(handle) == at)
local grip = game:holdGcHandle(handle)
assert(grip:address() == at)
grip:drop()
game:freeGcHandle(handle)
raises("no GC handle", game.gcHandleTarget, game, 0)

-- One is left for unloading to release
local hold = game:hold(at)
assert(hold:address() == at)
hold:drop()
game:hold(at)

-- Called with text, as the workbench does
local heal = types:outline(kind, "Game.Player:Heal(System.Single)").rows[1]
assert(heal.params[1].opens == "Game.Player" and heal.params[1].pointer and heal.params[2].holds == "number")
local spawning = types:outline(kind, "Game.Player:Spawn(System.Int32)").rows[1]
assert(spawning.opens == "Game.Player" and spawning.pointer and spawning.params[1].holds == "signed")
assert(#heal.params == 2 and heal.params[1].name == "this" and heal.params[1].type == "Game.Player" and heal.params[2].type == "float")
local made = types:call(kind, "Game.Player:Spawn(System.Int32)", { " 20 " })
local there = made:match("^(0x%x+) Game.Player$")
assert(there and types:call(kind, heal.fullName, { there, "2.5" }) == "22")
assert(types:call(kind, "Game.Player:Heal(System.Int32, System.String)", { there, "0x3", '"a \\"b\\""' }) == '"a \\"b\\""')
assert(types:call(kind, "Game.Player:get_Name()", { there }) == "null")
assert(types:call(kind, "Game.Spot:Sum()", { ("0x%x"):format(game:get(tonumber(there), "at").object) }) == "0")
assert(types:call(kind, "Game.Player:Move(Game.Spot)", { there, ("0x%x"):format(game:get(at, "at").object) }) == '{"x": 0, "y": 0}')
assert(types:call(kind, "Game.Player:Move(Game.Spot)", { there, '{"x": 1.5, "y": -2}' }) == '{"x": 3, "y": 0}')
assert(types:call(kind, "Game.Player:Move(Game.Spot)", { there, '{"y": 4}' }) == '{"x": 1.5, "y": -2}')
raises("no z in Spot", types.call, types, kind, "Game.Player:Move(Game.Spot)", { there, '{"z": 4}' })
raises("isn't a System.Single", types.call, types, kind, "Game.Player:Move(Game.Spot)", { there, '{"x": "lots"}' })
raises("out of mana", types.call, types, kind, "Game.Player:Fail()", { there })
raises("isn't a System.Int32", types.call, types, kind, "Game.Player:Spawn(System.Int32)", { "lots" })
raises("it takes 1, not 0", types.call, types, kind, "Game.Player:Spawn(System.Int32)", {})
raises("no object at", types.call, types, kind, "Game.Player:get_Name()", { "0x40" })
-- Skry's declarations find the same, by address or through the runtime
assert(types:call("example.script", "CSharp.deltaTime", {}) == "0.25")
assert(types:call("", "CSharp.heal", { there, "1" }) == "26" and types:call("", "CSharp.healBy", { there, "1", "me" }) == '"me"')
raises("out of mana", types.call, types, "", "CSharp.fail", { there })
raises("amount: ", types.call, types, "", "CSharp.heal", { there, "lots" })
raises("CSharp.heal takes 2, not 1", types.call, types, "", "CSharp.heal", { there })
raises("isn't a function", types.call, types, "", "CSharp.count", {})

local hook = wraith:hooks():hook(C.heal, function(hook, healed, amount)
    return hook.original(healed, amount * 2) + (healed.health > 0 and 1000 or 0)
end)
player.health = 10
assert(C.heal(player, 5) == 1020 and player.health == 20)
hook:remove()
assert(C.heal(player, 5) == 25)

-- The game's own calls are hooked, even after .NET recompiles them
if real then
    local runs, saw = 0, 0
    local function round(method, wanted)
        return game:invoke("Game.Round:" .. method, { { object = at }, { integer = 100 }, { integer = wanted } }).integer
    end
    local heal = wraith:hooks():hook(C.heal, function(hook, healed, amount)
        runs = runs + 1
        if runs % 50 == 0 then game:invoke("Game.Round:Collect", {}) end
        saw = hook.original(healed, amount)
        return 5000
    end)
    local rank = wraith:hooks():hook(C.rank, function(hook, ranked, more) return hook.original(ranked, more) + 7 end)
    local health = game:get(at, "health").integer
    for _ = 1, 20 do
        round("Heals", 5000)
        round("Ranks", health + 7)
        tasks:delay(50)
    end
    assert(round("Heals", 5000) == 100 and round("Ranks", health + 7) == 100 and saw == health)
    heal:remove()
    rank:remove()
    assert(round("Heals", health) == 100 and round("Ranks", health) == 100)

    -- As in C
    assert(game:invoke("Game.Round:Structs", { { object = at } }).text == "1 2 3.5 4 True 4 3.5")
    local grow = wraith:hooks():hook(C.grow, function(hook, player, box, by)
        assert(box.at.x == 1 and box.to.y == 4 and by == 0.5)
        box.at.y = 20
        local grown = hook.original(player, box, by * 2)
        grown.to.y = 40
        return grown
    end)
    local swap = wraith:hooks():hook(C.swap, function(hook, spot, flip)
        local swapped = hook.original(spot, flip)
        swapped.y = swapped.y + 1
        return swapped
    end)
    assert(game:invoke("Game.Round:Structs", { { object = at } }).text == "1 20 4 40 True 40 5")
    grow:remove()
    swap:remove()

    -- What a method throws gets past a hook on it
    local fail = wraith:hooks():hook(C.fail, function(hook, player) hook.original(player) end)
    assert(game:invoke("Game.Round:Fails", { { object = at } }).text == "out of mana")
    fail:remove()
end
raises("uses text or lists", function() wraith:hooks():hook(C.healBy, function() end) end)
print("worked on " .. kind)
