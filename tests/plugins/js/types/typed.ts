// What JS's types let a script write, and what they catch. Checked by tsc, never run
const mob = Oracle.mob;
const hp: number = mob.hp;
mob.at.x = hp;
Oracle.count = 6;
const hurt: Oracle.Mob | null = Oracle.hurt(mob, 3);
const at: number | bigint = Oracle.addresses.mob();
const size: number = Oracle.Mob.size;
Oracle.Mob.at(at)?.spots[1].y.toFixed();
Oracle.Mob.at(mob);
Oracle.echo({ id: 1, y: 2, flags: { on: true } }).note?.length;
Oracle.reversed('ab').length;
Oracle.keep();

// A script's own trait doesn't need `drop`, but one it receives has it
Oracle.measure({ area: (scale) => scale, name: () => 'mine', check: (limit) => limit, later: async (n) => n });
Oracle.square(3).drop();
const later: Promise<number> = Oracle.square(3).later(1);

const hook = wraith.hooks().hook(Oracle.hurt, (hook, mob, by) => hook.original(mob, by * 2), { direct: true });
const original: Oracle.Mob | null = hook.original(mob, 1);
wraith.hooks().hookAt(at, Example.code, (context) => context.more, { context: { more: 3 } }).remove();
await wraith.tasks().delay(1);
print(hurt, size, later, original, require('./util'));
console.warn('done');

// @ts-expect-error a static's of its type
Oracle.count = 'six';
// @ts-expect-error a constant can't be set
Oracle.answer = 1;
// @ts-expect-error `y` has no default
Oracle.echo({ id: 1, flags: {} });
// @ts-expect-error there's no such color
Oracle.echo({ id: 1, y: 0, flags: {}, color: 'pink' });
// @ts-expect-error a hook gives what its function does
wraith.hooks().hook(Example.code, () => 'text');
// @ts-expect-error not a shape
Oracle.measure(wraith);
// @ts-expect-error there's no such function
Oracle.nothing();
