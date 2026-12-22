// A test plugin using only its generated code. Logs when it starts, draws and stops, and from a task.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Skry;
using SkryRt;
using Wraith;
using Wraith.Ui;

sealed class Fake : IPluginMain
{
    Api wraith;

    public Task start(Api w)
    {
        wraith = w;
        wraith.log().write(Level.info, "started"u8);
        var drawing = new Drawing(wraith);
        wraith.graphics().render(Renderer.From(drawing));
        wraith.phases().after<DrawUi>(Fn_0void.Owned(drawing.Draw));
        Bind();
        var worked = new System.Threading.ManualResetEventSlim();
        wraith.tasks().spawn(() => Worked(worked));
        worked.Wait();
        return Task.CompletedTask;
    }

    async void Worked(System.Threading.ManualResetEventSlim done)
    {
        var group = wraith.tasks().group();
        group.start(Work);
        var all = await group.wait();
        group.Dispose();
        if (!all || !await wraith.tasks().sleep(1_000_000)) wraith.log().write(Level.err, "couldn't wait"u8);
        done.Set();
    }

    /// A task: uses some memory, timed, with a collection walking its stack.
    unsafe void Work()
    {
        var scope = wraith.scope("work"u8);
        var entered = scope.enter();
        var heap = wraith.heap();
        var memory = heap.alloc(64, 16, 0);
        GC.Collect();
        if (memory != null) wraith.log().write(Level.info, found() && Saves() && Opened() && change() ? "worked"u8 : "couldn't change code"u8);
        if (memory != null) heap.free(memory, 64, 16, 0);
        scope.leave(entered);
    }

    /// Leaves its context and bindings for unloading to clean up.
    void Bind()
    {
        var input = wraith.input();
        var context = input.context(false);
        context.bindKey("Example.Look.key"u8, new BindOptions(), e =>
        {
            if (e.what.as_press() is not { } control) return;
            wraith.log().write(Level.info, control.as_key() == Key.f8 && e.to == InputTo.binding ? "pressed"u8 : "pressed wrong"u8);
        });
        context.enable(true);
    }

    /// A window, hidden. One's left for its unloading to end.
    bool Opened()
    {
        var windows = wraith.windows();
        var shape = new WindowShape { rect = new Wraith.Math.Rect { width = 300, height = 200 }, decorated = false };
        windows.create(shape);
        var window = windows.create(shape);
        var right = window.rect().width == 300 && windows.monitors().Length != 0;
        window.Dispose();
        return right;
    }

    static Detour_fn0void hooked, left;

    /// Tests that `At` locations are found, by name too, or missing. Same for the game's C#
    unsafe bool found()
    {
        wraith.addresses().add("Example.named", "kernel32.dll!GetCurrentProcessId");
        if (Example.Globals.process() != Environment.ProcessId || Example.Globals.again() != Example.Globals.process() || Example.Globals.nowhere() != null) return false;
        try
        {
            Example.Globals.heal(null, 1);
            return false;
        }
        catch (SkryException<ManagedError> e)
        {
            return e.Error is ManagedError.NotRunning or ManagedError.NotFound;
        }
    }

    /// Tests that settings start with their defaults, then change and notify. Resets them, as other plugins depend on it.
    unsafe bool Saves()
    {
        var look = wraith.settings().of<Example.Look>();
        var now = look.get();
        if (now.scale != 1.5f || now.title.ToString() != "first") return false;
        var heard = new System.Threading.ManualResetEventSlim();
        if (look.changed(Setting_fn1pc_Tvoid<Example.Look>.Owned(x => { if (x.scale == 2.5f && x.title.ToString() == "second") heard.Set(); })).table == null) return false;
        now.scale = 2.5f;
        now.title = Skry.Str.Of("second"u8);
        look.set(now);
        var right = heard.Wait(5000) && look.get().scale == 2.5f;
        now.scale = 1.5f;
        now.title = Skry.Str.Of("first"u8);
        look.set(now);
        return right;
    }

    /// Writes a function, then patches and hooks it.
    unsafe bool change()
    {
        var code = wraith.code();
        var at = code.alloc(64, 0);
        wraith.memory().write(at, code.assemble("mov eax, 1\nret"u8, at));
        var function = (delegate* unmanaged[Cdecl]<uint>)at;
        var written = (byte*)at;
        var patch = code.patchAsm(written, "mov eax, 2"u8, new PatchOptions { expect = Skry.Str.Of("mov eax, 1"u8) });
        if (function() != 2) return false;
        patch.Dispose();

        // In place of `mov eax, 1`
        var hooks = wraith.hooks();
        var mid = hooks.mid(written, cpu =>
        {
#if SKRY_X86
            cpu->eax = 40;
#else
            cpu->rax = 40;
#endif
        }, new MidHookOptions { replace = 5 });
        fixed (Detour_fn0void* into = &hooked)
            if (hooks.add((void*)function, Example.Fn_0u32.Owned(() => ((delegate* unmanaged[Cdecl]<uint>)hooked.original)() + 2), into, new HookOptions()) != 0) return false;
        var right = function() == 42;
        hooked.hook.Dispose();
        mid.Dispose();
        // Left for its unloading to take out
        fixed (Detour_fn0void* into = &left)
            right &= hooks.add((void*)function, Example.Fn_0u32.Owned(() => ((delegate* unmanaged[Cdecl]<uint>)left.original)() + 2), into, new HookOptions()) == 0;
        return right;
    }

    public Task stop()
    {
        wraith.log().write(Level.info, "stopped"u8);
        return Task.CompletedTask;
    }
}

sealed class Drawing(Api wraith) : IRenderer
{
    bool drew;
    bool hopped;

    /// D3D11's, or Vulkan's with the swapchain the tests give it.
    static bool Known(Frame frame) => frame.device.as_vulkan() is { } v
        ? v.swapchain == 7ul << 32 && v.copyable
        : frame.device.as_d3d11() != null && frame.size.width != 0;

    public void attach(Frame frame)
    {
        drew = false;
        wraith.log().write(Level.info, Known(frame) ? "attached"u8 : "attached wrong"u8);
    }

    public void resizing() { }

    public void detach() => wraith.log().write(Level.info, "detached"u8);

    public void Dispose() { }

    /// Its code moves as it awaits: to two phases of a frame, then back to a worker.
    async void Hop()
    {
        var phases = wraith.phases();
        var tasks = wraith.tasks();
        var right = false;
        try
        {
            await tasks.toPhase<DrawUi>(When.before);
            // The tests draw on a worker at times, which off fibers is both
            var before = phases.isOn<Render>();
            await tasks.toPhase<Present>(When.after);
            var after = phases.isOn<Render>();
            // It starts once it's awaited, however long that takes
            var back = tasks.toWorker();
            System.Threading.Thread.Sleep(50);
            await back;
            right = before && after && tasks.isOnWorker();
        }
        catch (SkryException<PhaseError>) { }
        wraith.log().write(Level.info, right ? "hopped"u8 : "hopped wrong"u8);
    }

    /// On the game's frames, once for each device, then hops from one with none.
    public void Draw()
    {
        if (drew)
        {
            if (hopped || wraith.graphics().frame() is not null) return;
            hopped = true;
            Hop();
            return;
        }
        drew = true;
        var right = wraith.graphics().frame() is { } frame && Known(frame) && wraith.phases().isOn<Render>();
        wraith.log().write(Level.info, right ? "drew"u8 : "drew wrong"u8);
    }
}

namespace Wraith
{
    public static partial class Entry
    {
        public static partial IPluginMain entry() => new Fake();
    }
}
