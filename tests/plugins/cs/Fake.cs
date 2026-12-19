// A test plugin using only its generated code. Logs when it starts, draws and stops, and from a task.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Skry;
using SkryRt;
using Wraith;
using Wraith.Ui;

sealed class Fake : PluginMain_Impl
{
    Api wraith;

    public uint apiLevel() => Wraith.Globals.api_level;

    public Promise<StartError> start(Api w)
    {
        wraith = w;
        wraith.log().write(Level.info, Skry.Str.Of("started"u8));
        var drawing = new Drawing(wraith);
        wraith.graphics().render(Renderer.From(drawing));
        wraith.phases().after<DrawUi>(Fn_0void.Owned(drawing.Draw));
        Bind();
        var worked = new System.Threading.ManualResetEventSlim();
        wraith.tasks().spawn(Fn_0void.Owned(() => Worked(worked)));
        worked.Wait();
        return Promise<StartError>.From(new Started());
    }

    async void Worked(System.Threading.ManualResetEventSlim done)
    {
        var group = wraith.tasks().group();
        group.start(Fn_0void.Owned(Work));
        var all = await group.waitAsync();
        group.drop();
        if (!all || !await wraith.tasks().sleepAsync(1_000_000)) wraith.log().write(Level.err, Skry.Str.Of("couldn't wait"u8));
        done.Set();
    }

    /// A task: uses some memory, timed, with a collection walking its stack.
    unsafe void Work()
    {
        var scope = wraith.scope(Skry.Str.Of("work"u8));
        var entered = scope.enter();
        var heap = wraith.heap();
        var memory = heap.alloc(64, 16);
        GC.Collect();
        if (memory != null) wraith.log().write(Level.info, found() && Saves() && Opened() && change() ? Skry.Str.Of("worked"u8) : Skry.Str.Of("couldn't change code"u8));
        if (memory != null) heap.free(memory, 64, 16);
        scope.leave(entered);
    }

    /// Leaves its context and bindings for unloading to clean up.
    void Bind()
    {
        var input = wraith.input();
        var context = input.context(false);
        context.bindKey(Skry.Str.Of("Example.Look.key"u8), new BindOptions(), Fn_1InputEventvoid.Owned(e =>
        {
            if (e.what.as_press() is not { } control) return;
            wraith.log().write(Level.info, control.as_key() == Key.f8 && e.to == InputTo.binding ? Skry.Str.Of("pressed"u8) : Skry.Str.Of("pressed wrong"u8));
        })).Get();
        context.enable(true);
    }

    /// A window, hidden. One's left for its unloading to end.
    bool Opened()
    {
        var windows = wraith.windows();
        var shape = new WindowShape { rect = new Wraith.Math.Rect { width = 300, height = 200 }, decorated = false };
        windows.create(shape);
        var window = windows.create(shape);
        var right = window.rect().width == 300 && windows.monitors().len != 0;
        window.drop();
        return right;
    }

    static readonly unsafe nuint* original = (nuint*)NativeMemory.AllocZeroed(2, (nuint)sizeof(nuint));

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static unsafe uint TwoMore() => ((delegate* unmanaged[Cdecl]<uint>)*original)() + 2;

    /// Tests that `At` locations are found, by name too, or missing. Same for the game's C#
    unsafe bool found()
    {
        wraith.addresses().add(Skry.Str.Of("Example.named"u8), Skry.Str.Of("kernel32.dll!GetCurrentProcessId"u8));
        return Example.Globals.process() == Environment.ProcessId && Example.Globals.again() == Example.Globals.process() && Example.Globals.nowhere() == null && Example.Globals.heal(null, 1).error is ManagedError.NotRunning or ManagedError.NotFound;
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
        var at = code.alloc(64, 0).Get();
        var bytes = code.assemble(Skry.Str.Of("mov eax, 1\nret"u8), at).Get();
        if (wraith.memory().write(at, bytes) != default) return false;
        var function = (delegate* unmanaged[Cdecl]<uint>)at;
        var patch = code.patch(at, Skry.Str.Of("mov eax, 2"u8), new PatchOptions { expect = Skry.Str.Of("mov eax, 1"u8) }).Get();
        if (function() != 2) return false;
        patch.drop();

        // In place of `mov eax, 1`
        var hooks = wraith.hooks();
        var mid = hooks.mid(at, Fn_1pCpuvoid.Owned(cpu =>
        {
#if SKRY_X86
            cpu->eax = 40;
#else
            cpu->rax = 40;
#endif
        }), new MidHookOptions { replace = 5 }).Get();
        var detour = (nuint)(delegate* unmanaged[Cdecl]<uint>)&TwoMore;
        var hook = hooks.add(at, detour, new HookOptions { original = original }).Get();
        var right = function() == 42;
        hook.drop();
        mid.drop();
        // Left for its unloading to take out
        hooks.add(at, detour, new HookOptions { original = original + 1 }).Get();
        return right;
    }

    public Done stop()
    {
        wraith.log().write(Level.info, Skry.Str.Of("stopped"u8));
        return Done.From(new Stopped());
    }
}

sealed class Drawing(Api wraith) : Renderer_Impl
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
        wraith.log().write(Level.info, Known(frame) ? Skry.Str.Of("attached"u8) : Skry.Str.Of("attached wrong"u8));
    }

    public void resizing() { }

    public void detach() => wraith.log().write(Level.info, Skry.Str.Of("detached"u8));

    public void drop() { }

    /// Its code moves as it awaits: to two phases of a frame, then back to a worker.
    async void Hop()
    {
        var phases = wraith.phases();
        var tasks = wraith.tasks();
        if (await tasks.toPhaseAsync<DrawUi>(When.before) != default) return;
        // The tests draw on a worker at times, which off fibers is both
        var before = phases.isOn<Render>();
        if (await tasks.toPhaseAsync<Present>(When.after) != default) return;
        var after = phases.isOn<Render>();
        if (await tasks.toWorkerAsync() != default) return;
        wraith.log().write(Level.info, before && after && tasks.isOnWorker() ? Skry.Str.Of("hopped"u8) : Skry.Str.Of("hopped wrong"u8));
    }

    /// On the game's frames, once for each device, then hops from one with none.
    public void Draw()
    {
        if (drew)
        {
            if (hopped || wraith.graphics().frame().Get() is not null) return;
            hopped = true;
            Hop();
            return;
        }
        drew = true;
        var right = wraith.graphics().frame().Get() is { } frame && Known(frame) && wraith.phases().isOn<Render>();
        wraith.log().write(Level.info, right ? Skry.Str.Of("drew"u8) : Skry.Str.Of("drew wrong"u8));
    }
}

/// Done already, with no error.
unsafe sealed class Started : Promise_Impl<StartError>
{
    public bool settled() => true;

    public Failure take(StartError* @out)
    {
        *@out = default;
        return 0;
    }

    public void then(Fn_0void task, Queue where)
    {
        task.Call();
        task.Drop();
    }

    public bool cancel() => true;

    public void drop() { }
}

/// Finished already.
sealed class Stopped : Done_Impl
{
    public bool settled() => true;

    public Failure take() => 0;

    public void then(Fn_0void task, Queue where)
    {
        task.Call();
        task.Drop();
    }

    public bool cancel() => true;

    public void drop() { }
}

static class Exports
{
    static readonly PluginMain plugin = PluginMain.From(new Fake());

    [UnmanagedCallersOnly(EntryPoint = "wraith_plugin", CallConvs = new[] { typeof(CallConvCdecl) })]
    static PluginMain Entry() => plugin;
}
