// Where the runtime has things, read from its own structures as it gives no other way.

using System;
using System.Collections.Concurrent;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;

namespace Wraith.Clr;

static unsafe class Layout
{
    /// From an object's start, its `MethodTable` pointer counted.
    public static uint Offset(nuint field)
    {
        // A `FieldDesc` is its type, flags, then this in 27 bits, the same since .NET Core 1
        var offset = *(uint*)((byte*)field + sizeof(nint) + 4) & 0x7ffffff;
        return offset + (uint)sizeof(nint);
    }

    public static uint Size(Type t)
    {
        if (t.ContainsGenericParameters || t.IsInterface || t.IsByRef || t.IsPointer || t.IsFunctionPointer || t == typeof(void)) return 0;
        if (t.IsValueType) return (uint)(sizeof(nint) + RuntimeHelpers.SizeOf(t.TypeHandle));
        // `MethodTable` has flags, then the size before the object. Unchanged since .NET Core 1
        return *(uint*)((byte*)t.TypeHandle.Value + 4) - (uint)sizeof(nint);
    }

    /// The `Module` an assembly's types have in their `MethodTable`s.
    public static nuint Module(Assembly a)
    {
        // Every module has this type
        var t = a.ManifestModule.ModuleHandle.GetRuntimeTypeHandleFromMetadataToken(0x02000001);
        return *(nuint*)((byte*)t.Value + 0x10 + sizeof(nint));
    }
}

static class Statics
{
    static readonly ConcurrentDictionary<FieldInfo, nuint> places = new();

    /// Its address, after its type's static constructor has run, or 0 if it has no fixed one.
    public static nuint Place(FieldInfo f)
    {
        if (!f.IsStatic || f.IsLiteral || f.DeclaringType is not { ContainsGenericParameters: false } owner || IsPerThread(f)) return 0;
        if (places.TryGetValue(f, out var at)) return at;
        RuntimeHelpers.RunClassConstructor(owner.TypeHandle);
        // Uses C#'s `&Type.field`, as there's no other way to ask
        var get = new DynamicMethod("", typeof(nuint), Type.EmptyTypes, owner.Module, true);
        var il = get.GetILGenerator();
        il.Emit(OpCodes.Ldsflda, f);
        il.Emit(OpCodes.Conv_U);
        il.Emit(OpCodes.Ret);
        at = get.CreateDelegate<Func<nuint>>()();
        if (!owner.IsCollectible) places[f] = at;
        return at;
    }

    public static bool IsPerThread(FieldInfo f) => f.IsStatic && f.IsDefined(typeof(ThreadStaticAttribute), false);
}
