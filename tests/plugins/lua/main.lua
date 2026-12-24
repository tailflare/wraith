-- The fake plugin in Lua: it logs as it starts, works in a task, draws, and logs as it stops
local util = require("./util")

local function found()
    wraith:addresses():add("Example.named", "kernel32.dll!GetCurrentProcessId")
    assert(Example.process() ~= 0 and Example.again() == Example.process())
    assert(Example.addresses.process() == Example.addresses.again())
    local ok, why = pcall(Example.nowhere)
    assert(not ok and tostring(why):find("nowhere"), tostring(why))
    ok, why = pcall(Example.heal, nil, 1)
    assert(not ok and why.error == "NotRunning", tostring(why))
end

-- Its settings are as declared, then as changed, which it hears
local function saves()
    local look, heard = wraith:settings():of(Example.Look), nil
    local now = look:get()
    assert(now.scale == 1.5 and now.title == "first" and now.key[1].control.key == "f8" and #now.key == 1)
    look:changed(function(value) heard = value end)
    look:set({ scale = 2.5, title = "second", key = {} })
    while not heard do wraith:tasks():delay(1) end
    assert(heard.scale == 2.5 and heard.title == "second" and #heard.key == 0 and look:get().scale == 2.5)
    local group = wraith:settings():list()[1]
    assert(group.name == "Example.Look" and group.settings[1].value.number == 2.5)
    wraith:settings():set({ plugin = group.plugin, group = group.name, setting = "key" }, { keys = now.key })
    assert(look:get().key[1].control.key == "f8")
end

-- Writes a function, then patches and hooks it
local function change()
    local code = wraith:code()
    local at = code:alloc(64, 0)
    wraith:memory():write(at, code:assemble("mov eax, 1\nret", at))
    wraith:addresses():add("Example.made", string.format("0x%x", at))
    assert(Example.code() == 1)
    local patch = code:patchAsm(at, "mov eax, 2", { expect = "mov eax, 1" })
    assert(Example.code() == 2)
    patch:drop()

    local hooks = wraith:hooks()
    local mid = hooks:mid(at, function(cpu)
        if pcall(function() return cpu.rax end) and cpu.rax then cpu.rax = 40 else cpu.eax = 40 end
    end, { replace = 5 })
    local hook = hooks:hook(Example.code, function(hook) return hook.original() + 2 end, { enabled = false })
    -- One's left for its unloading to take out
    hooks:hookAt(at, Example.code, function(hook, context) return hook.original() + context.more end, { context = { more = 3 } })
    assert(Example.code() == 43, Example.code())
    hook:enable()
    assert(Example.code() == 45, Example.code())
    hook:disable()
    assert(Example.code() == 43)
    hook:enable()
    hook:remove()
    assert(Example.code() == 43)
    mid:drop()
    assert(Example.code() == 4)
end

-- Bindings, whose context stays for its unloading to end
local function bind()
    local input = wraith:input()
    local context = input:context(false)
    local chord = input:chord("f8")
    assert(chord.control.key == "f8" and input:chordText(chord) == "F8" and not input:chord("nothing"))
    context:bind(chord, {}, function(event)
        if not event.what.press then return end
        util.said(event.what.press.key == "f8" and event.to == "binding" and "pressed" or "pressed wrong")
    end)
    -- The newest takes it, as F8 too
    context:bindKey(Example.Look, "key", {}, function(event)
        if event.what.press then util.said(event.to == "binding" and "pressed" or "pressed wrong") end
    end)
    assert(not pcall(context.bindKeyNamed, context, "Example.Look.scale", {}, function() end))
    assert(not pcall(context.bind, context, { control = { mouseAxis = "wheelY" } }, {}, function() end))
    context:enable(true)
    assert(context:isEnabled() and input:gameHas("keyboard") and not input:isHeld({ key = "f8" }))
    local told = {}
    local mode = input:pushMode({ takes = { pads = true }, cursor = true }, function(active) told[#told + 1] = active end, function() end)
    assert(mode:isActive() and told[1] and not input:gameHas("pad") and input:mode().cursor)
    mode:drop()
    assert(#told == 1 and input:gameHas("pad") and not input:mode().cursor)
end

-- A window, hidden, then a tool, which draws on a thread of its own
local function opened()
    local windows = wraith:windows()
    local shape = { rect = { x = 0, y = 0, width = 300, height = 200 }, decorated = false }
    windows:create(shape)
    local window = windows:create(shape)
    assert(window:rect().width == 300 and windows:monitors()[1].primary)
    window:drop()

    local frames, built = 0, 0
    local tool = wraith:tools():add({ key = "tools", title = "Example", size = { width = 300, height = 200 } }, function(seen)
        if seen then frames = frames + 1 end
    end)
    local panel = tool:add({ key = "list", title = "List" }, function(ui)
        built = built + 1
        ui:text("Built " .. built)
    end)
    tool:mode("all", function(at) at:tabs({ "list" }) end)
    while frames < 3 or built < 1 do wraith:tasks():delay(1) end
    assert(tool:isOpen())
    local before = built
    panel:changed()
    while built == before do wraith:tasks():delay(1) end
    tool:setOpen(false)
    assert(not tool:isOpen())
    tool:drop()
    -- This one's for its plugin's unloading
    wraith:tools():add({ key = "left", title = "Left" }, function() end)
end

-- D3D11's, or Vulkan's with the swapchain the tests give it
local function known(frame)
    local vulkan = frame.device.vulkan
    if vulkan then return vulkan.swapchain == 7 * 2 ^ 32 and vulkan.copyable end
    return frame.device.d3d11 ~= nil and frame.size.width ~= 0
end

-- On the game's frames, once for each device
local drew, hopped = false, false

-- Moves with its task: to two phases of a frame, then back to a worker
local function hop()
    local phases = wraith:phases()
    local tasks = wraith:tasks()
    -- A coroutine moves alone, and its caller stays
    local moving = wraith:async(function()
        tasks:toPhase(Wraith.DrawUi, "before")
        local there = phases:isOn(Wraith.Render) and not tasks:isOnWorker()
        tasks:toWorker()
        return there and tasks:isOnWorker()
    end)
    assert(tostring(moving) == "Promise (pending)" and tasks:isOnWorker())
    assert(moving:await(), "a coroutine moved wrong")
    tasks:toPhase(Wraith.DrawUi, "before")
    local before = phases:isOn(Wraith.Render) and not tasks:isOnWorker()
    tasks:toPhase(Wraith.Present, "after")
    local after = phases:isOn(Wraith.Render)
    tasks:toWorker()
    util.said(before and after and tasks:isOnWorker() and "hopped" or "hopped wrong")
end

wraith:graphics():render({
    attach = function(_, frame)
        drew = false
        util.said(known(frame) and "attached" or "attached wrong")
    end,
    resizing = function() end,
    detach = function() util.said("detached") end,
})
wraith:phases():after(Wraith.DrawUi, function()
    if drew then
        if not hopped and not wraith:graphics():frame() then
            hopped = true
            -- From a hook's handler, which returns first
            wraith:hooks():hook(Example.code, function()
                wraith:tasks():spawn(hop)
                return 9
            end)
            assert(Example.code() == 9)
        end
        return
    end
    drew = true
    local frame = wraith:graphics():frame()
    util.said(frame and known(frame) and wraith:phases():isOn(Wraith.Render) and "drew" or "drew wrong")
end)

-- Its own file, waited for in place, then in a coroutine that yields
local function reads()
    local files = wraith:files()
    local whole = files:read("plugin", "main.lua")
    assert(whole:find("^%-%-") and files:info("plugin", "main.lua").size == #whole)
    assert(wraith:async(function() return files:read("plugin", "main.lua") end):await() == whole)
    local read, why = pcall(files.read, files, "plugin", "gone.lua")
    assert(not read and tostring(why):find("read: NotFound"), why)
end

wraith:log():write("info", "started")
bind()
local tasks = wraith:tasks()
local group = tasks:group()
group:start(function()
    tasks:delay(1)
    found()
    saves()
    opened()
    change()
    reads()
    require("./oracle")
    util.said("worked")
end)
group:wait()
group:drop()

function stop()
    util.said("stopped")
end
