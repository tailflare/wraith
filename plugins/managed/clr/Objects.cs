// Objects by address for native code. Each stays pinned until 64 more have been returned, so the caller has time to hold it.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading;

namespace Wraith.Clr;

static unsafe class Objects
{
    static readonly PinnedGCHandle<object?>[] recent = new PinnedGCHandle<object?>[64];
    static int next;

    static Objects()
    {
        foreach (ref var h in recent.AsSpan()) h = new(null);
    }

    public static nuint Give(object? o)
    {
        if (o == null) return 0;
        recent[(uint)Interlocked.Increment(ref next) % (uint)recent.Length].Target = o;
        return Unsafe.As<object, nuint>(ref o);
    }

    public static object? At(nuint address) => address == 0 ? null : Unsafe.As<nuint, object>(ref address);

    public static nuint Hold(nuint address) => (nuint)PinnedGCHandle<object?>.ToIntPtr(new(At(address)));

    public static nuint Held(nuint handle) => Give(PinnedGCHandle<object?>.FromIntPtr((nint)handle).Target);

    public static void Release(nuint handle) => PinnedGCHandle<object?>.FromIntPtr((nint)handle).Dispose();

    /// Overlays a boxed value, whose bytes come right after its `MethodTable`.
    sealed class Boxed
    {
#pragma warning disable CS0649
        public byte First;
#pragma warning restore CS0649
    }

    static object Box(Type t, nuint at) => at == 0 ? RuntimeHelpers.GetUninitializedObject(t) : RuntimeHelpers.Box(ref *(byte*)at, t.TypeHandle)!;

    static void Unbox(Type t, object box, nuint into) => Unsafe.CopyBlockUnaligned(ref *(byte*)into, ref Unsafe.As<Boxed>(box).First, (uint)RuntimeHelpers.SizeOf(t.TypeHandle));

    /// Reads a `t` from native code: a pointer to a value's bytes, or the object or pointer itself.
    public static object? Read(Type t, nuint at)
    {
        if (t.IsByRef)
        {
            var of = t.GetElementType()!;
            return of.IsValueType ? Box(of, at) : At(at == 0 ? 0 : *(nuint*)at);
        }
        if (t.IsPointer) return Pointer(t, at);
        if (t.IsFunctionPointer) return (nint)at;
        return t.IsValueType ? Box(t, at) : At(at);
    }

    static object Pointer(Type t, nuint at) => System.Reflection.Pointer.Box((void*)at, t);

    /// Puts `value` back where a `ref t` was read from.
    public static void Write(Type t, nuint at, object? value)
    {
        if (at == 0) return;
        if (t.IsValueType) Unbox(t, value!, at);
        else *(nuint*)at = Give(value);
    }
}
