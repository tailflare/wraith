// Where the runtime stores things, read from its structures as there's no API.

using System;
using System.Collections.Concurrent;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;

namespace Wraith.Clr;

static unsafe class Layout
{
    /// From the object's start, including the `MethodTable` pointer.
    public static uint Offset(nuint field)
    {
        // Type, flags, then the offset in 27 bits. Unchanged since .NET Core 1
        var offset = *(uint*)((byte*)field + sizeof(nint) + 4) & 0x7ffffff;
        return offset + (uint)sizeof(nint);
    }

    public static uint Size(Type t)
    {
        if (t.ContainsGenericParameters || t.IsInterface || t.IsByRef || t.IsPointer || t.IsFunctionPointer || t == typeof(void)) return 0;
        if (t.IsValueType) return (uint)(sizeof(nint) + RuntimeHelpers.SizeOf(t.TypeHandle));
        // Flags, then the size including the word before the object. Unchanged since .NET Core 1
        return *(uint*)((byte*)t.TypeHandle.Value + 4) - (uint)sizeof(nint);
    }

    /// The `Module` in the `MethodTable`s of its types.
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

    /// Runs the static constructor first. 0 if it has no fixed address.
    public static nuint Place(FieldInfo f)
    {
        if (!f.IsStatic || f.IsLiteral || f.DeclaringType is not { ContainsGenericParameters: false } owner || IsPerThread(f)) return 0;
        if (places.TryGetValue(f, out var at)) return at;
        RuntimeHelpers.RunClassConstructor(owner.TypeHandle);
        // IL's `&Type.field`, as there's no API for it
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
