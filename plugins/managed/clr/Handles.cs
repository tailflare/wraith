// Turns types, fields, methods and assemblies into numbers for native code, and back. Null once unloaded, and never blocks unloading.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;

namespace Wraith.Clr;

static class Handles
{
    sealed class Id(nuint value)
    {
        public readonly nuint Value = value;
    }

    static readonly object gate = new();

    static readonly ConditionalWeakTable<Assembly, Id> assemblyIds = new();
    static readonly Dictionary<nuint, WeakReference<Assembly>> assemblies = [];

    // Types that can unload. Gives null once they have
    static readonly Dictionary<nint, WeakReference<Type>> unloadable = [];

    // The declaring types, needed to find a field or method by its handle
    static readonly Dictionary<nint, WeakReference<Type>> owners = [];

    // The runtime has no handles for consts
    static readonly ConditionalWeakTable<FieldInfo, Id> constIds = new();
    static readonly Dictionary<nuint, WeakReference<FieldInfo>> consts = [];
    static readonly List<FieldInfo> lasting = [];

    public static nuint Of(Assembly a)
    {
        lock (gate)
        {
            if (assemblyIds.TryGetValue(a, out var id)) return id.Value;
            id = new Id((nuint)assemblies.Count + 1);
            assemblyIds.Add(a, id);
            assemblies[id.Value] = new(a);
            return id.Value;
        }
    }

    public static Assembly? Assembly(nuint id)
    {
        lock (gate) return assemblies.TryGetValue(id, out var w) && w.TryGetTarget(out var a) ? a : null;
    }

    public static nuint Of(Type? t)
    {
        if (t == null) return 0;
        nint h;
        try
        {
            h = t.TypeHandle.Value;
        }
        catch (NotSupportedException)
        {
            return 0;
        }
        if (t.IsCollectible) lock (gate) unloadable[h] = new(t);
        return (nuint)h;
    }

    public static Type? Type(nuint h)
    {
        if (h == 0) return null;
        lock (gate)
        {
            if (unloadable.TryGetValue((nint)h, out var w)) return w.TryGetTarget(out var t) ? t : null;
        }
        var found = System.Type.GetTypeFromHandle(RuntimeTypeHandle.FromIntPtr((nint)h));
        // A type from a call can unload too
        if (found is { IsCollectible: true }) lock (gate) unloadable[(nint)h] = new(found);
        return found;
    }

    public static nuint Of(FieldInfo f)
    {
        if (!f.IsLiteral) return Owned(f.FieldHandle.Value, f.DeclaringType!);
        lock (gate)
        {
            if (constIds.TryGetValue(f, out var id)) return id.Value;
            // The runtime's handles are aligned, so odd ones are ours
            id = new Id(2 * (nuint)consts.Count + 1);
            constIds.Add(f, id);
            consts[id.Value] = new(f);
            if (!f.Module.Assembly.IsCollectible) lasting.Add(f);
            return id.Value;
        }
    }

    public static FieldInfo? Field(nuint h)
    {
        if ((h & 1) != 0) lock (gate) return consts.TryGetValue(h, out var w) && w.TryGetTarget(out var f) ? f : null;
        return Owner(h) is { } t ? FieldInfo.GetFieldFromHandle(RuntimeFieldHandle.FromIntPtr((nint)h), t) : null;
    }

    public static nuint Of(MethodBase m) => Owned(m.MethodHandle.Value, m.DeclaringType!);

    public static MethodBase? Method(nuint h) => Owner(h) is { } t ? MethodBase.GetMethodFromHandle(RuntimeMethodHandle.FromIntPtr((nint)h), t) : null;

    static nuint Owned(nint h, Type owner)
    {
        lock (gate) if (!owners.TryGetValue(h, out var w) || !w.TryGetTarget(out var t) || t != owner) owners[h] = new(owner);
        return (nuint)h;
    }

    static RuntimeTypeHandle? Owner(nuint h)
    {
        if (h == 0) return null;
        lock (gate) return owners.TryGetValue((nint)h, out var w) && w.TryGetTarget(out var t) ? t.TypeHandle : null;
    }

    /// Every loaded assembly. Forgets cached data of unloaded ones.
    public static Assembly[] Assemblies()
    {
        lock (gate) foreach (var (h, w) in owners.ToArray()) if (!w.TryGetTarget(out _)) owners.Remove(h);
        return AppDomain.CurrentDomain.GetAssemblies();
    }
}
