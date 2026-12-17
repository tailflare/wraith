
--- This plugin's Wraith.
---@type Wraith.Api
wraith = nil

--- Writes to its log.
---@param ... any
function print(...) end

--- Runs a file once, giving what it returned: `./x` is `x.lua` beside this one, a bare id that
--- plugin's `lib.lua`.
---@param name string
---@return any
function require(name) end

--- An address, or a view, which is where it is.
---@alias Wraith.Script.Address integer|table|userdata|nil

--- A struct itself, like `Example.Weather`, for what's asked of its type.
---@class Wraith.Script.Struct<T>

---@class Wraith.Script.HookOptions
---@field context? any What the handler's `context` parameter gets.
---@field disabled? boolean Starts disabled.
---@field pointer? boolean The address is a function pointer, like a vtable's, so only calls through it are hooked.
---@field direct? boolean Runs the handler on the game's own stack, for one called very often.

---@class Wraith.Script.Hook
---@field original fun(...: any): any Calls on: the hook before it, or the game's function.
local Hook = {}

function Hook:enable() end

--- Calls pass straight on till it's enabled.
function Hook:disable() end

function Hook:remove() end

---@class Wraith.Hooks
local Hooks = {}

--- Hooks a game function. `handler` gets its arguments, and what it returns is what the game gets. A
--- parameter named `hook` gets the hook instead, and one named `context` gets `options.context`.
---@param target function
---@param handler function
---@param options? Wraith.Script.HookOptions
---@return Wraith.Script.Hook
function Hooks:hook(target, handler, options) end

--- Hooks what's at `address`, called as `target` is.
---@param address Wraith.Script.Address
---@param target function
---@param handler function
---@param options? Wraith.Script.HookOptions
---@return Wraith.Script.Hook
function Hooks:hookAt(address, target, handler, options) end
