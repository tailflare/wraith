// Stubs that let native code hook a .NET method. The garbage collector can move objects and only stops at known points, so native code can't replace a method directly.
// The method jumps to `bridge`, a matching method that pins its objects and calls `entry`, a C function. `entry` then calls back into the original, so hooks go on `entry`.
// Arguments are passed as in C: objects, pointers and `ref`s as addresses, `bool` as a byte, `char` as two, enums as numbers and structs as bytes.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using Given = Wraith.Managed.Clr;

namespace Wraith.Clr;

static unsafe class Doors
{
    static readonly object gate = new();
    static readonly Dictionary<MethodBase, Given.Door> doors = [];

    // Native code has them
    static readonly List<object> lasting = [];

    public static Given.Door Of(MethodBase m)
    {
        lock (gate)
        {
            if (!doors.TryGetValue(m, out var door)) doors[m] = door = Make(m, doors.Count);
            return door;
        }
    }

    /// How a type's passed to C and back.
    enum As
    {
        Nothing,

        /// A plain number.
        Number,
        Object,

        /// A `ref` or pointer.
        Place,

        /// A struct a register holds, as a number its size.
        Bits,

        /// A struct by where a copy of it is, as x64 has the rest.
        Copy,

        /// A struct on the stack, as x86 has them, four bytes at a time.
        Words,
    }

    sealed class Passed
    {
        public readonly Type Type;
        public readonly As How;
        public readonly uint Size;

        /// What C has for it, `Words` as many of it.
        public readonly Type Native;

        public int Count => How == As.Words ? (int)(Size + 3) / 4 : 1;

        public Passed(Type t, bool given)
        {
            Type = t;
            (How, Native) = (As.Number, t);
            if (t.IsEnum) t = Enum.GetUnderlyingType(t);
            if (t == typeof(void)) (How, Native) = (As.Nothing, t);
            else if (t.IsByRef || t.IsPointer || t.IsFunctionPointer) (How, Native) = (As.Place, typeof(nint));
            else if (!t.IsValueType) (How, Native) = (As.Object, typeof(nint));
            else if (t.IsPrimitive) Native = t == typeof(bool) ? typeof(byte) : t == typeof(char) ? typeof(ushort) : t;
            else
            {
                if (t.IsByRefLike || HasObjects(t)) throw new NotSupportedException($"{Names.Full(t)} has references in it, which can't go out to a hook");
                Size = (uint)RuntimeHelpers.SizeOf(t.TypeHandle);
                if (given && sizeof(nint) == 4) (How, Native) = (As.Words, typeof(uint));
                else (How, Native) = Size switch
                {
                    1 => (As.Bits, typeof(byte)),
                    2 => (As.Bits, typeof(ushort)),
                    4 => (As.Bits, typeof(uint)),
                    8 => (As.Bits, typeof(ulong)),
                    _ => (As.Copy, typeof(nint)),
                };
            }
        }

        static bool HasObjects(Type t) => (bool)typeof(RuntimeHelpers).GetMethod(nameof(RuntimeHelpers.IsReferenceOrContainsReferences))!.MakeGenericMethod(t).Invoke(null, null)!;
    }

    static Given.Door Make(MethodBase m, int id)
    {
        var owner = m.DeclaringType!;
        if (m.IsGenericMethod || owner.IsGenericType) throw new NotSupportedException("it's generic, so its code is others' too");
        if (m.IsAbstract || m.GetMethodBody() == null) throw new NotSupportedException("it has no code of its own");
        if ((m.CallingConvention & CallingConventions.VarArgs) != 0) throw new NotSupportedException("it takes any number");
        var original = (nuint*)NativeMemory.AllocZeroed((nuint)sizeof(nuint));
        var gives = new Passed(m is MethodInfo i ? i.ReturnType : typeof(void), false);
        Passed? on = m.IsStatic ? null : new(owner.IsValueType ? owner.MakeByRefType() : owner, true);
        var takes = m.GetParameters().Select(p => new Passed(p.ParameterType, true)).ToArray();
        Passed[] all = on == null ? takes : [on, .. takes];

        Type[] native = [.. gives.How == As.Copy ? [typeof(nint)] : Type.EmptyTypes, .. all.SelectMany(x => Enumerable.Repeat(x.Native, x.Count))];
        var entry = Entry(m, id, gives, on, takes, native, original);
        return new() { bridge = Bridge(m, id, gives, all, native, entry), entry = entry, original = original };
    }

    /// The method's replacement, which calls out to `entry`.
    static nuint Bridge(MethodBase m, int id, Passed gives, Passed[] all, Type[] native, nuint entry)
    {
        // An instance's takes where to put a big struct after its object, not first as this would
        var placed = gives.How == As.Copy && !m.IsStatic;
        List<Type> takes = [.. all.Select(x => x.Type)];
        if (placed) takes.Insert(1, gives.Type.MakeByRefType());
        var made = new DynamicMethod($"hooked {m.Name}", placed ? typeof(nint) : gives.Type, [.. takes], m.Module, true);
        var il = made.GetILGenerator();
        var result = gives.How == As.Nothing ? null : il.DeclareLocal(gives.How == As.Copy ? gives.Type : gives.Native);

        // Objects stay where they are while they're out
        LocalBuilder Pinned(int at, Type type)
        {
            var local = il.DeclareLocal(type, true);
            il.Emit(OpCodes.Ldarg, (short)at);
            il.Emit(OpCodes.Stloc, local);
            return local;
        }

        int ArgOf(int i) => placed && i > 0 ? i + 1 : i;
        var pins = all.Select((x, i) => x.How == As.Object ? Pinned(ArgOf(i), typeof(object)) : x.Type.IsByRef ? Pinned(ArgOf(i), x.Type) : null).ToArray();
        var into = placed ? Pinned(1, gives.Type.MakeByRefType()) : null;

        il.Emit(OpCodes.Ldc_I4, id);
        il.Emit(OpCodes.Call, Method(nameof(Calls.Out)));
        if (gives.How == As.Copy)
        {
            if (into != null) il.Emit(OpCodes.Ldloc, into);
            else il.Emit(OpCodes.Ldloca, result!);
            il.Emit(OpCodes.Conv_U);
        }
        for (var i = 0; i < all.Length; i++)
        {
            var x = all[i];
            var arg = (short)ArgOf(i);
            switch (x.How)
            {
                case As.Object:
                    il.Emit(OpCodes.Ldloca, pins[i]!);
                    il.Emit(OpCodes.Ldind_I);
                    break;
                case As.Place when pins[i] is { } pin:
                    il.Emit(OpCodes.Ldloc, pin);
                    il.Emit(OpCodes.Conv_U);
                    break;
                case As.Bits:
                    il.Emit(OpCodes.Ldarga, arg);
                    il.Emit(OpCodes.Ldobj, x.Native);
                    break;
                case As.Copy:
                    il.Emit(OpCodes.Ldarga, arg);
                    il.Emit(OpCodes.Conv_U);
                    break;
                case As.Words:
                    for (var at = 0; at < x.Count; at++)
                    {
                        il.Emit(OpCodes.Ldarga, arg);
                        il.Emit(OpCodes.Ldc_I4, 4 * at);
                        il.Emit(OpCodes.Add);
                        il.Emit(OpCodes.Ldind_U4);
                    }
                    break;
                default:
                    il.Emit(OpCodes.Ldarg, arg);
                    break;
            }
        }
        Address(il, entry);
        il.EmitCalli(OpCodes.Calli, CallingConvention.Cdecl, gives.How == As.Copy ? typeof(nint) : gives.Native, native);
        if (gives.How == As.Copy) il.Emit(OpCodes.Pop);
        else if (result != null) il.Emit(OpCodes.Stloc, result);
        // Throws what the method did
        il.Emit(OpCodes.Call, Method(nameof(Calls.Back)));
        switch (gives.How)
        {
            case As.Nothing:
                break;
            case As.Object:
                il.Emit(OpCodes.Ldloca, result!);
                il.Emit(OpCodes.Ldind_Ref);
                break;
            case As.Bits:
                il.Emit(OpCodes.Ldloca, result!);
                il.Emit(OpCodes.Ldobj, gives.Type);
                break;
            case As.Copy when into != null:
                il.Emit(OpCodes.Ldloc, into);
                il.Emit(OpCodes.Conv_U);
                break;
            default:
                il.Emit(OpCodes.Ldloc, result!);
                break;
        }
        il.Emit(OpCodes.Ret);
        lasting.Add(made);
        // Compiles it on the first call. There's no public way to get its address.
        var handle = (RuntimeMethodHandle)typeof(DynamicMethod).GetMethod("GetMethodDescriptor", BindingFlags.Instance | BindingFlags.NonPublic)!.Invoke(made, null)!;
        return (nuint)handle.GetFunctionPointer();
    }

    /// A C function that calls the code at `original`.
    static nuint Entry(MethodBase m, int id, Passed gives, Passed? on, Passed[] takes, Type[] native, nuint* original)
    {
        var given = gives.How == As.Copy ? typeof(nint) : gives.Native;
        var made = new DynamicMethod($"original {m.Name}", given, native, m.Module, true);
        var il = made.GetILGenerator();
        var result = gives.How == As.Nothing ? null : il.DeclareLocal(gives.Type.IsByRef ? typeof(nint) : gives.Type);
        var back = gives.How == As.Object ? il.DeclareLocal(typeof(nint)) : null;
        var arg = gives.How == As.Copy ? 1 : 0;

        // Only as `Warm` calls it
        var used = il.DefineLabel();
        Address(il, (nuint)original);
        il.Emit(OpCodes.Ldind_I);
        il.Emit(OpCodes.Brtrue, used);
        if (given != typeof(void)) il.Emit(OpCodes.Ldloc, il.DeclareLocal(given));
        il.Emit(OpCodes.Ret);
        il.MarkLabel(used);

        // Put together before the `try`, where the stack can't be used so
        var buffers = new Dictionary<Passed, LocalBuilder>();
        var from = arg + (on == null ? 0 : 1);
        foreach (var x in takes)
        {
            if (x.How == As.Words)
            {
                var buffer = buffers[x] = il.DeclareLocal(typeof(nint));
                il.Emit(OpCodes.Ldc_I4, 4 * x.Count);
                il.Emit(OpCodes.Conv_U);
                il.Emit(OpCodes.Localloc);
                il.Emit(OpCodes.Stloc, buffer);
                for (var at = 0; at < x.Count; at++)
                {
                    il.Emit(OpCodes.Ldloc, buffer);
                    il.Emit(OpCodes.Ldc_I4, 4 * at);
                    il.Emit(OpCodes.Add);
                    il.Emit(OpCodes.Ldarg, (short)(from + at));
                    il.Emit(OpCodes.Stind_I4);
                }
            }
            from += x.Count;
        }

        il.BeginExceptionBlock();
        il.Emit(OpCodes.Ldc_I4, id);
        il.Emit(OpCodes.Call, Method(nameof(Calls.In)));
        foreach (var x in on == null ? takes : [on, .. takes])
        {
            switch (x.How)
            {
                case As.Object:
                    il.Emit(OpCodes.Ldarga, (short)arg);
                    il.Emit(OpCodes.Ldind_Ref);
                    break;
                case As.Bits:
                    il.Emit(OpCodes.Ldarga, (short)arg);
                    il.Emit(OpCodes.Ldobj, x.Type);
                    break;
                case As.Copy:
                    il.Emit(OpCodes.Ldarg, (short)arg);
                    il.Emit(OpCodes.Ldobj, x.Type);
                    break;
                case As.Words:
                    il.Emit(OpCodes.Ldloc, buffers[x]);
                    il.Emit(OpCodes.Ldobj, x.Type);
                    break;
                default:
                    il.Emit(OpCodes.Ldarg, (short)arg);
                    break;
            }
            arg += x.Count;
        }
        Address(il, (nuint)original);
        il.Emit(OpCodes.Ldind_I);
        il.EmitCalli(OpCodes.Calli, on == null ? CallingConventions.Standard : CallingConventions.HasThis, gives.Type, takes.Select(x => x.Type).ToArray(), null);
        if (result != null)
        {
            if (gives.Type.IsByRef) il.Emit(OpCodes.Conv_U);
            il.Emit(OpCodes.Stloc, result);
        }
        if (back != null)
        {
            il.Emit(OpCodes.Ldloc, result!);
            il.Emit(OpCodes.Call, typeof(Objects).GetMethod(nameof(Objects.Give))!);
            il.Emit(OpCodes.Stloc, back);
        }
        il.BeginCatchBlock(typeof(Exception));
        il.Emit(OpCodes.Ldc_I4, id);
        il.Emit(OpCodes.Call, Method(nameof(Calls.Threw)));
        il.EndExceptionBlock();
        switch (gives.How)
        {
            case As.Nothing:
                break;
            case As.Object:
                il.Emit(OpCodes.Ldloc, back!);
                break;
            case As.Bits:
                il.Emit(OpCodes.Ldloca, result!);
                il.Emit(OpCodes.Ldobj, gives.Native);
                break;
            case As.Copy:
                il.Emit(OpCodes.Ldarg_0);
                il.Emit(OpCodes.Ldloc, result!);
                il.Emit(OpCodes.Stobj, gives.Type);
                il.Emit(OpCodes.Ldarg_0);
                break;
            default:
                il.Emit(OpCodes.Ldloc, result!);
                break;
        }
        il.Emit(OpCodes.Ret);
        var made_ = made.CreateDelegate(DelegateOf(given, native));
        lasting.Add(made_);
        var entry = (nuint)Marshal.GetFunctionPointerForDelegate(made_);
        Warm(entry, given, native);
        return entry;
    }

    /// Calls `entry` once with nothing to run. Its first call restarts after compiling, which would run a hook twice.
    static void Warm(nuint entry, Type gives, Type[] takes)
    {
        var made = new DynamicMethod("warm", null, Type.EmptyTypes, typeof(Doors).Module, true);
        var il = made.GetILGenerator();
        foreach (var t in takes) il.Emit(OpCodes.Ldloc, il.DeclareLocal(t));
        Address(il, entry);
        il.EmitCalli(OpCodes.Calli, CallingConvention.Cdecl, gives, takes);
        if (gives != typeof(void)) il.Emit(OpCodes.Pop);
        il.Emit(OpCodes.Ret);
        made.CreateDelegate<Action>()();
    }

    static void Address(ILGenerator il, nuint at)
    {
        il.Emit(OpCodes.Ldc_I8, (long)at);
        il.Emit(OpCodes.Conv_U);
    }

    static MethodInfo Method(string name) => typeof(Calls).GetMethod(name)!;

    static readonly ModuleBuilder types = AssemblyBuilder.DefineDynamicAssembly(new("wraith-doors"), AssemblyBuilderAccess.Run).DefineDynamicModule("wraith-doors");
    static readonly Dictionary<string, Type> delegates = [];

    public static bool IsOurs(Assembly a) => a == types.Assembly;

    /// A delegate C can call that gives `gives` and takes `takes`, as a generic one can't be.
    static Type DelegateOf(Type gives, Type[] takes)
    {
        var name = string.Join(' ', takes.Prepend(gives).Select(t => t.Name));
        if (delegates.TryGetValue(name, out var found)) return found;
        var t = types.DefineType(name, TypeAttributes.Sealed | TypeAttributes.Public, typeof(MulticastDelegate));
        t.SetCustomAttribute(new(typeof(UnmanagedFunctionPointerAttribute).GetConstructor([typeof(CallingConvention)])!, [CallingConvention.Cdecl]));
        t.DefineConstructor(MethodAttributes.RTSpecialName | MethodAttributes.HideBySig | MethodAttributes.Public, CallingConventions.Standard, [typeof(object), typeof(nint)]).SetImplementationFlags(MethodImplAttributes.Runtime);
        t.DefineMethod("Invoke", MethodAttributes.Public | MethodAttributes.HideBySig | MethodAttributes.NewSlot | MethodAttributes.Virtual, gives, takes).SetImplementationFlags(MethodImplAttributes.Runtime);
        return delegates[name] = t.CreateType();
    }
}

/// This thread's calls that are out, so what a method throws gets past the native code between.
public static class Calls
{
    struct Call
    {
        public int Door;
        public Exception? Thrown;
    }

    [ThreadStatic] static List<Call>? here;

    public static void Out(int door) => (here ??= []).Add(new() { Door = door });

    /// The last out is back.
    public static void Back()
    {
        var calls = here!;
        var thrown = calls[^1].Thrown;
        calls.RemoveAt(calls.Count - 1);
        if (thrown != null) ExceptionDispatchInfo.Throw(thrown);
    }

    /// `door`'s method's being called.
    public static void In(int door) => Set(door, null);

    /// It threw, which is rethrown when its call returns. Without a call out, there's nobody to tell.
    public static void Threw(Exception e, int door) => Set(door, e);

    static void Set(int door, Exception? e)
    {
        if (here is not { Count: > 0 } calls || calls[^1].Door != door) return;
        CollectionsMarshal.AsSpan(calls)[^1].Thrown = e;
    }
}
