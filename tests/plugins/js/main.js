// The test plugin in JS. Logs when it starts, after its first await, when it draws and when it stops
const util = await import("./util");

function found() {
    wraith.addresses().add("Example.named", "kernel32.dll!GetCurrentProcessId");
    util.assert(Example.process() !== 0 && Example.again() === Example.process());
    util.assert(Example.addresses.process() === Example.addresses.again());
    util.raises("nowhere", () => Example.nowhere());
    util.raises("NotRunning", () => Example.heal(null, 1));
}

// Its settings are as declared, then as changed, which it hears
async function saves() {
    const look = wraith.settings().of(Example.Look);
    const now = look.get();
    util.assert(now.scale === 1.5 && now.title === "first" && now.key.length === 1 && now.key[0].control.key === "f8");
    const changed = new Promise((resolve) => look.changed(resolve));
    look.set({ ...now, scale: 2.5, title: "second", key: [] });
    const heard = await changed;
    util.assert(heard.scale === 2.5 && heard.title === "second" && heard.key.length === 0 && look.get().scale === 2.5);
    const group = wraith.settings().list()[0];
    util.assert(group.name === "Example.Look" && group.settings[0].value.number === 2.5);
    wraith.settings().set({ plugin: group.plugin, group: group.name, setting: "key" }, { keys: now.key });
    util.assert(look.get().key[0].control.key === "f8");
}

// Writes a function, then patches and hooks it
function change() {
    const code = wraith.code();
    const at = code.alloc(64, 0);
    wraith.memory().write(at, code.assemble("mov eax, 1\nret", at));
    wraith.addresses().add("Example.made", "0x" + at.toString(16));
    util.assert(Example.code() === 1);
    const patch = code.patchAsm(at, "mov eax, 2", { expect: "mov eax, 1" });
    util.assert(Example.code() === 2);
    patch.drop();

    const hooks = wraith.hooks();
    const mid = hooks.mid(at, (cpu) => {
        if (cpu.rax !== undefined) cpu.rax = 40; else cpu.eax = 40;
    }, { replace: 5 });
    const hook = hooks.hook(Example.code, (hook) => hook.original() + 2, { enabled: false });
    // One's left for its unloading to take out
    hooks.hookAt(at, Example.code, function (hook, context) { return hook.original() + context.more; }, { context: { more: 3 } });
    util.assert(Example.code() === 43, Example.code());
    hook.enable();
    util.assert(Example.code() === 45, Example.code());
    hook.disable();
    util.assert(Example.code() === 43);
    hook.enable();
    hook.remove();
    util.assert(Example.code() === 43);
    mid.drop();
    util.assert(Example.code() === 4);
}

// Bindings. Unloading cleans up the context
function bind() {
    const input = wraith.input();
    const context = input.context(false);
    const chord = input.chord("f8");
    util.assert(chord.control.key === "f8" && input.chordText(chord) === "F8" && !input.chord("nothing"));
    context.bind(chord, {}, (event) => {
        if (event.what.press) util.said(event.what.press.key === "f8" && event.to === "binding" ? "pressed" : "pressed wrong");
    });
    // The newest gets it, with F8 too
    context.bindKey(Example.Look, "key", {}, (event) => {
        if (event.what.press) util.said(event.to === "binding" ? "pressed" : "pressed wrong");
    });
    util.raises("Invalid", () => context.bindKeyNamed("Example.Look.scale", {}, () => {}));
    util.raises("Invalid", () => context.bind({ control: { mouseAxis: "wheelY" } }, {}, () => {}));
    context.enable(true);
    util.assert(context.isEnabled() && input.gameHas("keyboard") && !input.isHeld({ key: "f8" }));
    const told = [];
    const mode = input.pushMode({ takes: { pads: true }, cursor: true }, (active) => told.push(active), () => {});
    util.assert(mode.isActive() && told[0] && !input.gameHas("pad") && input.mode().cursor);
    mode.drop();
    util.assert(told.length === 1 && input.gameHas("pad") && !input.mode().cursor);
}

// A hidden window, then a tool whose panel is built on its own thread
async function opened() {
    const windows = wraith.windows();
    const shape = { rect: { x: 0, y: 0, width: 300, height: 200 }, decorated: false };
    windows.create(shape);
    const window = windows.create(shape);
    util.assert(window.rect().width === 300 && windows.monitors()[0].primary);
    window.drop();

    let frames = 0, built = 0, painted = 0;
    let holding = false, held = false, dropping = false;
    const tool = wraith.tools().add({ key: "tools", title: "Example", size: { width: 300, height: 200 } }, (seen) => {
        if (seen) frames++;
        if (!holding) return;
        held = true;
        while (!dropping) wraith.time().real();
    });
    const panel = tool.add({ key: "list", title: "List" }, (ui) => {
        built++;
        ui.text(`Built ${built}`);
        ui.canvas(20, () => { painted++; });
    });
    tool.mode("all", (at) => at.tabs(["list"]));
    while (frames < 3 || painted < 1) await wraith.tasks().delay(1);
    util.assert(tool.isOpen() && panel.isSeen());
    const before = built;
    panel.changed();
    while (built === before) await wraith.tasks().delay(1);
    tool.setOpen(false);
    util.assert(!tool.isOpen());
    // Dropped while its thread's JS is calling out, which has to come back first
    tool.setOpen(true);
    holding = true;
    while (!held) await wraith.tasks().delay(1);
    dropping = true;
    tool.drop();
    // For unloading this plugin
    wraith.tools().add({ key: "left", title: "Left" }, () => {});
}

// D3D11's, or Vulkan's with the swapchain the tests give it
function known(frame) {
    const { d3d11, vulkan } = frame.device;
    if (vulkan) return vulkan.swapchain === 7 * 2 ** 32 && vulkan.copyable;
    return d3d11 !== undefined && frame.size.width !== 0;
}

// On the game's frames, once for each device
let drew = false, hopped = false;
wraith.graphics().render({
    attach(frame) {
        drew = false;
        util.said(known(frame) ? "attached" : "attached wrong");
    },
    resizing() {},
    detach() { util.said("detached"); },
});
wraith.phases().after(Wraith.DrawUi, () => {
    if (drew) {
        if (hopped || wraith.graphics().frame()) return;
        hopped = true;
        // From a hook's handler, which returns first
        wraith.hooks().hook(Example.code, () => {
            hop();
            return 9;
        });
        util.assert(Example.code() === 9);
        return;
    }
    drew = true;
    const frame = wraith.graphics().frame();
    util.said(frame && known(frame) && wraith.phases().isOn(Wraith.Render) ? "drew" : "drew wrong");
});

// Its code moves as it awaits: to two phases of a frame, then back to a worker
async function hop() {
    const phases = wraith.phases();
    const tasks = wraith.tasks();
    await tasks.toPhase(Wraith.DrawUi, "before");
    const before = phases.isOn(Wraith.Render) && !tasks.isOnWorker();
    await tasks.toPhase(Wraith.Present, "after");
    const after = phases.isOn(Wraith.Render);
    await tasks.toWorker();
    util.assert(await tasks.sleep(1000000));
    util.said(before && after && tasks.isOnWorker() ? "hopped" : "hopped wrong");
}

// Its own file
async function reads() {
    const files = wraith.files();
    const whole = await files.read("plugin", "main.js");
    util.assert(whole.length > 0 && (await files.info("plugin", "main.js")).size === whole.length);
    let why;
    await files.read("plugin", "gone.js").catch((e) => { why = e; });
    util.assert(why?.name === "NotFound", why);
}

async function work() {
    await wraith.tasks().delay(1);
    found();
    await saves();
    await opened();
    change();
    await reads();
    await (await import("./oracle")).run();
    util.said("worked");
}

async function stop() {
    await working;
    util.said("stopped");
}

wraith.log().write("info", "started");
bind();
const working = work();
await working;
