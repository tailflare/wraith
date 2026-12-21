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
print(hurt, size, later, original, require('./util'));
console.warn('done');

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
// @ts-expect-error not a shape
Example.Oracle.measure(wraith);
// @ts-expect-error there's no such function
Example.Oracle.nothing();
