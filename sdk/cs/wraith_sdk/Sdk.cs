// Copied by `wraith sdk`. Runs a C# plugin's awaits on its Wraith tasks.
//
//     public static partial IPluginMain entry() => Sdk.Plugin(new Example());

using System;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

namespace Wraith;

public static unsafe class Sdk
{
    static Tasks tasks;

    /// Posts to the plugin's tasks. Set while the plugin runs, so awaits come back to them.
    public static readonly SynchronizationContext Context = new TasksContext();

    /// Runs `Task`s on the plugin's tasks, for `Task.Factory.StartNew`.
    public static readonly TaskScheduler Scheduler = new TasksScheduler();

    /// `plugin`, with its tasks given to the SDK as it starts.
    public static IPluginMain Plugin(IPluginMain plugin) => new Started(plugin);

    static Tasks Tasks => tasks.IsNull ? throw new InvalidOperationException("the plugin hasn't started") : tasks;

    sealed class Started(IPluginMain plugin) : IPluginMain
    {
        public Task start(Api wraith)
        {
            tasks = wraith.tasks();
            return Within(() => plugin.start(wraith));
        }

        public Task stop() => Within(plugin.stop);
    }

    static T Within<T>(Func<T> work)
    {
        var was = SynchronizationContext.Current;
        SynchronizationContext.SetSynchronizationContext(Context);
        try
        {
            return work();
        }
        finally
        {
            SynchronizationContext.SetSynchronizationContext(was);
        }
    }

    static void Spawn(Action work)
    {
        if (!Tasks.spawn(() => Within(() =>
        {
            work();
            return 0;
        }))) throw new InvalidOperationException("the plugin is stopping");
    }

    sealed class TasksContext : SynchronizationContext
    {
        public override void Post(SendOrPostCallback d, object? state) => Spawn(() => d(state));

        public override void Send(SendOrPostCallback d, object? state) => throw new NotSupportedException("a task can't be waited for, only awaited");

        public override SynchronizationContext CreateCopy() => this;
    }

    sealed class TasksScheduler : TaskScheduler
    {
        protected override void QueueTask(Task task) => Spawn(() => TryExecuteTask(task));

        protected override bool TryExecuteTaskInline(Task task, bool wasQueued) => false;

        protected override IEnumerable<Task>? GetScheduledTasks() => null;
    }

    /// A lock over `Tasks.lock`, which suspends a task while another has it.
    public sealed class Lock
    {
        // On the pinned heap, so it never moves
        readonly uint[] word = GC.AllocateArray<uint>(1, pinned: true);

        global::Wraith.Lock* At => (global::Wraith.Lock*)Unsafe.AsPointer(ref MemoryMarshal.GetArrayDataReference(word));

        /// Suspends till it has it. Dispose what it gives to unlock.
        public Task<Held> LockAsync() => Tasks.lockAsync(At, false).ContinueWith(_ => new Held(this), TaskContinuationOptions.ExecuteSynchronously);

        public bool TryLock(out Held held)
        {
            held = new Held(this);
            return Tasks.tryLock(At);
        }

        public readonly struct Held(Lock taken) : IDisposable
        {
            public void Dispose() => Tasks.unlock(taken.At);
        }
    }
}
