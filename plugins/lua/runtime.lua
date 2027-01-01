--- This script's Wraith, in `.wrs` code and consoles. A plugin's `lua` file gets it in `start` instead.
---@type Wraith.Api
wraith = nil

---@class Wraith.Api
local Api = {}

--- Runs `f(...)` as a coroutine of its own, whose async calls yield it rather than suspend the task.
---@param f fun(...): ...
---@param ... any
---@return Wraith.Promise
function Api:async(f, ...) end

--- What `wraith:async` gives.
---@class Wraith.Promise
local Promise = {}

--- What its function returned, or its error raised. Yields a coroutine of `wraith:async`, else suspends the task.
---@return any ...
function Promise:await() end

--- An error of a Skry error set, as raised. `tostring` gives `where: error: message`.
---@class Wraith.Script.Error
---@field error string Its name, like `NotFound`.
---@field message string What it says, else its name.
---@field where string Where it was raised.

--- Writes to its log.
---@param ... any
function print(...) end

--- Runs a file once, giving what it returned: `./x` is `x.lua` beside this one.
---@param name string
---@return any
function require(name) end

--- An address, or a view, which is where it is.
---@alias Wraith.Script.Address integer|table|userdata|nil

--- A struct itself, like `Example.Weather`, for what's asked of its type.
---@class Wraith.Script.Struct<T>

--- A struct of any type, like an IK solver's settings.
---@class Wraith.Script.Any
---@field type Wraith.Script.Struct<any>|string The struct or its full name. Always the name when read.
---@field value? table Missing fields get their defaults.

--- A trait itself, like `Example.Counter`, for what's asked of its type.
---@class Wraith.Script.Trait<T>

---@class Wraith.Script.HookOptions
---@field context? any What the handler's `context` parameter gets.
---@field enabled? boolean True unless it says.
---@field pointer? boolean The address is a function pointer, like a vtable's, so only calls through it are hooked.
---@field direct? boolean Runs the handler on the game's own stack, for one called very often.

---@class Wraith.Script.Hook
---@field original fun(...: any): any Calls on: the hook before it, or the game's function.
local Hook = {}

function Hook:enable() end

--- Skips the handler until it's enabled again.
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
