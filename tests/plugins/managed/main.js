// The game's C#, against tests/fakes/csharp.zig and tests/fakes/clr
const C = CSharp;

function assert(ok, why) {
    if (!ok) throw new Error(`assertion failed: ${why}`);
}

function raises(text, f) {
    let why;
    try { f(); } catch (e) { why = e; }
    assert(why !== undefined, `it didn't throw: ${text}`);
    assert(String(why).includes(text), String(why));
}

const named = (list, name) => list.find((x) => x.name === name);

const managed = wraith.managed(), tasks = wraith.tasks();
raises("NotRunning", () => C.spawn(5));
print("waiting for C#");
while (managed.all().length === 0) await tasks.delay(10);
const game = managed.all()[0];
const kind = game.info().kind;
assert({ mono: /^Unity Mono$/, il2cpp: /^Unity IL2CPP$/, coreclr: /^\.NET 1\d\./ }[kind].test(game.info().label), "info");

// Classes and members
assert(game.images().includes("Assembly-CSharp.dll"), "images");
assert(named(game.classes("Assembly-CSharp.dll"), "Game.Boss").parent === "Game.Player", "classes");
assert(named(game.fields("Game.Player"), "Most").value === 100, "fields");
assert(named(game.methods("Game.Player"), "Spawn").params[0].name === "health", "methods");
raises("no class Game.Nobody", () => game.find("Game.Nobody"));

// As types, alike with Skry's
const types = wraith.types();
while (!types.sources().some((s) => s.info.id === kind)) await tasks.delay(10);
assert(named(types.list(kind), "Game.Player").kind === "object", "list");
const health = named(types.outline(kind, "Game.Player").rows, "health");
assert(health.type === "int" && health.size === 4 && health.holds === "signed", "outline");
assert(named(types.outline("", "CSharp.Spot").rows, "y").offset === 4, "first with it");
assert(types.address(kind, "Game.Player:count") === types.address("example.script", "CSharp.count"), "address");

// Where things are
assert(C.kills === 7 && C.deltaTime() === 0.25, "statics");
C.count = 4;
assert(C.count === 4, "count");

// Methods as functions
const player = C.spawn(50);
assert(player.health === 50 && C.heal(player, 2.5) === 52 && C.healBy(player, 8, "a potion") === "a potion", "spawn");
const character = C.Character.at(player);
assert(character.health === 60 && character.doubled() === 120, "fields");
character.health = 61;
assert(player.health === 61, "set by name");
player.health = 60;
raises("can't find CSharp.Character.nothing", () => character.nothing);
const leader = C.Leader.at(player);
assert(leader.health === character.health && leader.doubled() === character.doubled());
assert(player.health === 60 && C.twice(player) === 120 && C.name(player) === null, "twice");
assert(C.name(C.named("Example")) === "Example" && C.name(C.boss()) === "the boss", "names");
raises("System.Exception: out of mana", () => C.fail(player));
assert(C.dance() === 0, "dance");

// Objects and values
const at = game.invoke("Game.Player:Spawn", [{ integer: 9 }]).object;
assert(game.classOf(at) === "Game.Player" && game.get(at, "health").integer === 9, "invoke");
game.set(at, "name", { text: "héllo" });
assert(game.get(at, "name").text === "héllo", "set");
assert(C.loot({ name: "gems", kind: "flyer", to: { x: 1, y: 2 }, counts: [1, 1] }) === "gems 2 2 2" && C.join(["a", "b"]) === "a b" && C.order({ amount: 8 }) === "8 null", "declared");
const hold = game.hold(at);
assert(hold.address() === at, "hold");
hold.drop();
game.hold(at);
assert(game.classOfType(game.typeHandle("Game.Player")) === "Game.Player" && game.classOf(game.typeObject("Game.Player")) === "System.RuntimeType", "types");
assert(game.callNative(game.address("UnityEngine.Time::get_frameCount")) === 12, "native");

// Called with text, as the workbench does
assert(named(types.outline(kind, "Game.Player").rows, "Heal").params[0].name === "this", "params");
const there = types.call(kind, "Game.Player:Spawn(System.Int32)", ["20"]).split(" ")[0];
assert(types.call(kind, "Game.Player:Heal(System.Single)", [there, "2.5"]) === "22" && types.call("", "CSharp.heal", [there, "1"]) === "23", "call");
const given = (method, value) => types.call(kind, `Game.Given:${method}`, [value]);
assert(given("Total(System.Int32[])", "[1, 2, 3]") === "6" && given("Total(System.Int32[])", "[]") === "0", "lists");
assert(given("Last(Game.Spot[])", '[{"x": 1}, {"x": 1, "y": 2.5}]') === "2.5", "structs in a list");
assert(given("Loot(Game.Loot)", '{"name": "gold", "kind": "Flyer", "counts": [7]}') === '"gold 2 0 7"' && given("Loot(Game.Loot)", "{}") === '"null 0 0 -1"', "fields");
assert(given("Order(Game.Order)", '{"note": "quick"}') === '"5 quick"' && given("Order(Game.Order)", "{}") === '"5 null"', "a new object");
assert(given("Any(System.Object)", "12") === '"Int32"' && given("Any(System.Object)", there) === '"Player"' && given("Any(System.Object)", "null") === '"null"', "any");
raises("no mana in Order", () => given("Order(Game.Order)", '{"mana": 1}'));
raises("b isn't a System.Int32", () => given("Total(System.Int32[])", '[1, "b"]'));
raises("out of mana", () => types.call(kind, "Game.Player:Fail()", [there]));

// A hook on its code
const hook = wraith.hooks().hook(C.heal, (hook, healed, amount) => hook.original(healed, amount * 2) + 1000);
player.health = 10;
assert(C.heal(player, 5) === 1020 && player.health === 20, "hook");
hook.remove();
assert(C.heal(player, 5) === 25, "removed");
raises("uses text or lists", () => wraith.hooks().hook(C.healBy, () => {}));
print(`worked on ${kind}`);
