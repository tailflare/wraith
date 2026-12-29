// Tests every kind of value both ways, and objects given and received, against tests/plugins/oracle.zig
import { assert, raises, rejects } from "./util";
const O = Example.Oracle;

export async function run() {
    // Structs, defaults, bitfields, optionals and 64 bits
    const p = O.echo({ id: 9, y: 1.5, flags: { on: true, level: 5 }, big: 2n ** 64n - 1n });
    assert(p.id === 9 && p.x === 3 && p.y === 1.5 && p.color === "green" && p.note === null && p.big === 2n ** 64n - 1n, p);
    assert(p.flags.on === true && p.flags.level === 5);
    assert(O.echo({ id: 1, y: 0, flags: {}, note: "hi", color: "blue" }).note === "hi");
    assert(O.echo({ id: 1, y: 0, flags: {}, big: 2 ** 52 }).big === 2 ** 52);
    raises("needs its y", () => O.echo({ id: 1, flags: {} }));
    raises("Example.Oracle.Color has no pink", () => O.echo({ id: 1, y: 0, flags: {}, color: "pink" }));
    raises("echo's point", () => O.echo(5));
    raises("fit", () => O.echo({ id: -1, y: 0, flags: {} }));
    raises("expected an integer", () => O.echo({ id: 1.5, y: 0, flags: {} }));
    raises("expected an integer", () => O.echo({ id: 1, y: 0, flags: {}, big: 2n ** 64n }));

    // Lists, bytes and unions
    assert(O.sum([p, { id: 1, x: 4, y: 0, flags: {} }]) === 7 && O.sum([]) === 0);
    const bytes = O.reversed(new Uint8Array([97, 0, 98]));
    assert(bytes instanceof Uint8Array && bytes.join() === "98,0,97");
    assert(O.reversed("ab")[0] === 98 && O.reversed(new Uint8Array(0)).length === 0);
    assert(O.either({ whole: 4 }).whole === 4 && O.either({ text: "t" }).text === "t" && O.either("none") === "none");
    raises("needs one of its members", () => O.either({}));

    // Constants, statics and views
    assert(O.answer === 42 && O.primes.length === 3 && O.primes[2] === 5);
    assert(O.count === 5);
    O.count = 6;
    assert(O.count === 6);
    raises("isn't a static", () => { O.answer = 1; });
    const mob = O.mob;
    assert(mob.hp === 100 && mob.at.x === 1 && mob.spots[1].y === 6 && mob.name === "boss" && mob.flags.level === 2);
    mob.at.x = 8;
    mob.at = { y: 9 };
    mob.flags = { on: false };
    assert(mob.at.x === 8 && mob.at.y === 9 && mob.flags.on === false && mob.flags.level === 2);
    const next = O.hurt(mob, 30);
    assert(mob.hp === 70 && +next === +mob.next && next.hp === 7 && next.next === null);
    assert(+O.Mob.at(O.addresses.mob()) === +mob && O.Mob.size > 0 && O.Mob.name === "Example.Oracle.Mob");
    assert(O.Mob.at(0) === null && mob.nothing === undefined && `${mob}`.startsWith("Example.Oracle.Mob 0x"));
    raises("can't read 4 bytes", () => O.Mob.at(16).hp);
    assert(mob.heal(5) === 75 && mob.hp === 75 && next.heal(1) === 8 && mob.missing === undefined);
    const ghost = O.ghost;
    assert(ghost.haunt(5) === 15 && ghost.hp === 15);
    const place = ghost.where(2);
    assert(place.x === 2 && place.y === 4 && place.z === 15);
    const brute = O.brute;
    assert(brute.heal(5) === 25 && O.Brute.heal(brute, 5) === 30 && brute.hp === 30 && brute.rage === 3);
    assert(+O.Brute.addresses.heal() === +O.Mob.addresses.heal() && O.Brute.nothing === undefined);
    const record = O.record;
    assert(record.id === 0x01020304 && record.scale === 1.5 && record.parts[1] === 2 && record.color === "blue" && record.last === 9);
    record.id = 5;
    record.scale = 0.25;
    record.parts = [7, 8];
    record.color = "green";
    assert(record.id === 5 && record.scale === 0.25 && record.parts[0] === 7 && record.color === "green");
    raises("call heal on its view", () => (0, mob.heal)(5));
    mob.hp = 70;
    const floats = O.lanes.floats;
    floats[0] += 0.5;
    O.lanes.floats = floats;
    assert(O.lanes.floats[0] === 1.5 && O.lanes.floats[3] === 4 && O.lanes.bits[0] === 0x3FC00000);
    assert(O.Boss.instance === null);
    O.boss = mob;
    assert(O.Boss.instance.hp === 70);
    O.boss = null;

    // Functions as arguments, and held after the call
    assert(O.apply((n) => n * 2, 21) === 42);
    assert(O.apply(() => { throw new Error("no"); }, 1) === 0);
    let times = 0;
    assert(O.keep((n) => { times += n; return 11; }) === 0);
    assert(O.keep(null) === 11 && times === 1 && O.keep(null) === 0);

    // A trait in JS, its errors by name, and its async function
    class Shape {
        width = 2;
        area(scale) { return this.width * scale; }
        name() { return "js shape"; }
        check(limit) {
            if (limit > 10) throw new Error("TooBig: past ten");
            if (limit === 0) throw new Error("whatever");
            if (limit === 5) throw Object.assign(new Error("five"), { name: "Missing" });
            return limit + 1;
        }
        async later(n) {
            await wraith.tasks().delay(5);
            if (n === 0) throw new Error("Missing");
            return n * 2;
        }
    }
    const shape = new Shape();
    assert(O.measure(shape) === 4 && O.describe(shape) === "a js shape");
    assert(O.checked(shape, 3) === 4);
    raises("TooBig: past ten", () => O.checked(shape, 11));
    raises("Failed", () => O.checked(shape, 0));
    assert(O.waited(shape, 4) === 8);
    raises("Missing", () => O.waited(shape, 0));
    assert(O.dropped() === 7, O.dropped());
    // It's itself again
    assert(O.same(shape) === shape && O.same(null) === null);

    // The oracle's, and where its base is wanted
    const square = O.square(3);
    assert(square.side() === 3 && square.area(2) === 18 && square.name() === "square" && `${square}` === "Example.Oracle.Square");
    raises("TooBig", () => square.check(11));
    const { side } = square;
    raises("call side on its object", () => side());
    assert(O.same(square).area(1) === 9 && +O.same(square) === +square);
    assert(O.measure(square) === 18);
    raises("expected a Example.Oracle.Shape", () => O.measure(wraith));

    // Promises settle in order while their work runs
    const order = [];
    await Promise.all([
        wraith.tasks().delay(30).then(() => order.push("late")),
        wraith.tasks().delay(1).then(() => order.push("early")),
    ]);
    assert(order.join() === "early,late");
    await rejects("later: out of memory", square.later(1));

    // Errors by name, and what's dropped at a block's end
    let why;
    try { O.checked(shape, 5); } catch (e) { why = e; }
    assert(why instanceof Error && why.name === "Missing" && why.message === "five" && why.where === "Example.Oracle.checked", why);
    raises("Missing: five", () => O.checked(shape, 5));
    await square.later(1).catch((e) => { why = e; });
    assert(why.message.startsWith("later"), why);
    {
        using small = O.square(2);
        assert(small.side() === 2);
    }
    assert(square.side() === 0);

    print("oracle done");
}
