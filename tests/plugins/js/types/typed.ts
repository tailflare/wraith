// What JS's types let a script write, and what they catch. Checked by tsc, never run
const mob = Example.Oracle.mob;
const hp: number = mob.hp;
mob.at.x = hp;
Example.Oracle.count = 6;
const hurt: Example.Oracle.Mob | null = Example.Oracle.hurt(mob, 3);
const at: number | bigint = Example.Oracle.addresses.mob();
const size: number = Example.Oracle.Mob.size;
Example.Oracle.Mob.at(at)?.spots[1].y.toFixed();
Example.Oracle.Mob.at(mob);
Example.Oracle.echo({ id: 1, y: 2, flags: { on: true } }).note?.length;
Example.Oracle.reversed('ab').length;
Example.Oracle.keep();

// A script's own trait doesn't need `drop`, but one it receives has it
Example.Oracle.measure({ area: (scale) => scale, name: () => 'mine', check: (limit) => limit, later: async (n) => n });
Example.Oracle.square(3).drop();
const later: Promise<number> = Example.Oracle.square(3).later(1);

const hook = wraith.hooks().hook(Example.Oracle.hurt, (hook, mob, by) => hook.original(mob, by * 2), { direct: true });
const original: Example.Oracle.Mob | null = hook.original(mob, 1);
wraith.hooks().hookAt(at, Example.code, (context) => context.more, { context: { more: 3 } }).remove();
await wraith.tasks().delay(1);

// A type's functions on its views, `using`, and a plugin's main
const healed: number = mob.heal(5) + Example.Oracle.Mob.heal(mob, 1);
{
    using square = Example.Oracle.square(2);
    square.side();
}
class Plugin implements Wraith.PluginMain {
    async start(wraith: Wraith.Api) { wraith.log().write('info', `${healed}`); }
    async stop() {}
}
new Plugin();
const spot: Wraith.Script.Error = Object.assign(new Error('gone'), { name: 'Missing', where: 'here' });
spot.where.length;
print(hurt, size, later, original);

// What it reads has every field, and what it writes needs only those without a default
const echoed: boolean = Example.Oracle.echo({ id: 1, y: 2, flags: {} }).flags.on;
Example.Oracle.echo(Example.Oracle.echo({ id: 1, y: 2, flags: { on: echoed } }));
console.warn('done');

// A trait itself, for what's asked of it
const provided = wraith.plugins().provide(Example.Oracle.Shape, { area: (scale) => scale, name: () => 'mine', check: (limit) => limit, later: async (n) => n });
provided?.drop();
const got: Example.Oracle.Shape | null = wraith.plugins().get(Example.Oracle.Shape);
got?.area(2).toFixed();

// @ts-expect-error a static's of its type
Example.Oracle.count = 'six';
// @ts-expect-error a constant can't be set
Example.Oracle.answer = 1;
// @ts-expect-error `y` has no default
Example.Oracle.echo({ id: 1, flags: {} });
// @ts-expect-error there's no such color
Example.Oracle.echo({ id: 1, y: 0, flags: {}, color: 'pink' });
// @ts-expect-error a hook gives what its function does
wraith.hooks().hook(Example.code, () => 'text');
// @ts-expect-error it's `by` it takes, not the view
mob.heal(mob);
// @ts-expect-error not a shape
Example.Oracle.measure(wraith);
// @ts-expect-error there's no such function
Example.Oracle.nothing();
// @ts-expect-error not all of a shape
wraith.plugins().provide(Example.Oracle.Shape, { area: (scale) => scale });
// @ts-expect-error a struct isn't a trait
wraith.plugins().get(Example.Oracle.Mob);
