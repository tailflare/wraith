// The game's .NET as `Reflector` describes it. Answers go in `Out`. Nothing throws, as games can refer to things that don't exist.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Skry;
using Given = Wraith.Managed.Clr;

namespace Wraith.Clr;

public static unsafe class Exports
{
    /// One of these, if `hash` is of the same `.skry`, which it isn't if another Wraith loaded this.
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static Given.Reflector Open(Str hash) => hash.ToString() == Given.Reflector.SkryHash ? only : default;

    static readonly Given.Reflector only = Given.Reflector.From(new Reflection());
}

sealed unsafe class Reflection : Given.Reflector_Impl
{
    const BindingFlags All = BindingFlags.DeclaredOnly | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;

    static T? Try<T>(Func<T> get)
    {
        try
        {
            return get();
        }
        catch (Exception)
        {
            return default;
        }
    }

    public Str version() => Out.Fresh().Text(Environment.Version.ToString());

    public Slice<Given.Assembly> assemblies()
    {
        var o = Out.Fresh();
        var list = new List<Given.Assembly>();
        foreach (var a in Handles.Assemblies()) if (a != typeof(Exports).Assembly && !Doors.IsOurs(a) && !Plugins.Has(a)) list.Add(new() { id = Handles.Of(a), name = o.Text(a.GetName().Name + ".dll"), module = Try(() => Layout.Module(a)) });
        return o.List(list);
    }

    public Slice<nuint> types(nuint assembly)
    {
        var o = Out.Fresh();
        if (Handles.Assembly(assembly) is not { } a) return default;
        Type?[] all;
        try
        {
            all = a.GetTypes();
        }
        catch (ReflectionTypeLoadException e)
        {
            // The ones that loaded
            all = e.Types;
        }
        return o.List(all.Select(Handles.Of).Where(h => h != 0).ToList());
    }

    public nuint find(nuint assembly, Str @namespace, Str name)
    {
        var full = @namespace.len == 0 ? name.ToString() : $"{@namespace}.{name}";
        return Try(() => Handles.Of(Handles.Assembly(assembly)?.GetType(full, false)));
    }

    public Given.Type describe(nuint type)
    {
        var o = Out.Fresh();
        if (Handles.Type(type) is not { } t) return default;
        var of = t.HasElementType ? t.GetElementType() : t.IsEnum ? Enum.GetUnderlyingType(t) : null;
        return new()
        {
            name = o.Text(t.Name),
            @namespace = t.IsNested ? default : o.Text(t.Namespace),
            fullName = o.Text(Names.Full(t)),
            parent = Handles.Of(t.BaseType),
            outer = t.IsNested ? Handles.Of(t.DeclaringType) : 0,
            assembly = Handles.Of(t.Assembly),
            of = Handles.Of(of),
            kind = Names.Kind(t),
            isValue = t.IsValueType,
            isEnum = t.IsEnum,
            isOpen = t.ContainsGenericParameters,
            size = Try(() => Layout.Size(t)),
        };
    }

    public Slice<nuint> nested(nuint type)
    {
        var o = Out.Fresh();
        return Handles.Type(type) is { } t ? o.List(t.GetNestedTypes(All).Select(Handles.Of).ToList()) : default;
    }

    public Slice<Given.Field> fields(nuint type)
    {
        var o = Out.Fresh();
        if (Handles.Type(type) is not { } t) return default;
        var list = new List<Given.Field>();
        foreach (var f in t.GetFields(All))
        {
            var id = Handles.Of(f);
            list.Add(new()
            {
                id = id,
                name = o.Text(f.Name),
                type = Try(() => Handles.Of(f.FieldType)),
                owner = type,
                flags = (uint)f.Attributes,
                offset = f.IsStatic ? 0 : Layout.Offset(id),
                isPerThread = Statics.IsPerThread(f),
            });
        }
        return o.List(list);
    }

    public Slice<Given.Method> methods(nuint type)
    {
        var o = Out.Fresh();
        if (Handles.Type(type) is not { } t) return default;
        return o.List(t.GetMethods(All).Cast<MethodBase>().Concat(t.GetConstructors(All)).Select(m => Describe(o, m)).ToList());
    }

    public Given.Method method(nuint method)
    {
        var o = Out.Fresh();
        return Handles.Method(method) is { } m ? Describe(o, m) : default;
    }

    static Given.Method Describe(Out o, MethodBase m)
    {
        var list = new List<Given.Param>();
        foreach (var p in Try(m.GetParameters) ?? []) list.Add(new() { name = o.Text(p.Name), type = Try(() => Handles.Of(p.ParameterType)) });
        return new()
        {
            id = Handles.Of(m),
            name = o.Text(m.Name),
            owner = Handles.Of(m.DeclaringType),
            gives = Try(() => Handles.Of(m is MethodInfo i ? i.ReturnType : typeof(void))),
            flags = (uint)m.Attributes,
            @params = o.List(list),
        };
    }

    public bool isAssignable(nuint to, nuint from) => Handles.Type(to) is { } t && t.IsAssignableFrom(Handles.Type(from));

    public bool constant(nuint field, ulong* into)
    {
        switch (Try(() => Handles.Field(field)?.GetRawConstantValue()))
        {
            case bool v: *into = v ? 1u : 0; return true;
            case char v: *into = v; return true;
            case sbyte v: *into = (ulong)v; return true;
            case byte v: *into = v; return true;
            case short v: *into = (ulong)v; return true;
            case ushort v: *into = v; return true;
            case int v: *into = (ulong)v; return true;
            case uint v: *into = v; return true;
            case long v: *into = (ulong)v; return true;
            case ulong v: *into = v; return true;
            case float v: *into = BitConverter.SingleToUInt32Bits(v); return true;
            case double v: *into = BitConverter.DoubleToUInt64Bits(v); return true;
            case string v: *into = Objects.Give(v); return true;
            default: return false;
        }
    }

    public nuint place(nuint field) => Try(() => Handles.Field(field) is { } f ? Statics.Place(f) : 0);

    public bool set(nuint field, nuint @object, nuint value)
    {
        try
        {
            if (Handles.Field(field) is not { } f) return false;
            f.SetValue(f.IsStatic ? null : Objects.At(@object), Objects.Read(f.FieldType, value));
            return true;
        }
        catch (Exception)
        {
            // Like a `static readonly`
            return false;
        }
    }

    public nuint overriding(nuint @object, nuint method)
    {
        if (Objects.At(@object) is not { } o || Handles.Method(method) is not MethodInfo m || m.DeclaringType is not { } owner) return 0;
        var type = o.GetType();
        if (owner.IsInterface) return Try(() =>
        {
            var map = type.GetInterfaceMap(owner);
            return map.TargetMethods[Array.IndexOf(map.InterfaceMethods, m)] is { } t ? Handles.Of(t) : 0;
        });
        var first = m.GetBaseDefinition();
        for (var t = type; t != null; t = t.BaseType)
        {
            if (t.GetMethods(All).FirstOrDefault(x => x.IsVirtual && x.GetBaseDefinition() == first) is { } found) return Handles.Of(found);
        }
        return 0;
    }

    public nuint code(nuint method) => Try(() => Handles.Method(method) is { } m ? Code(m) : 0);

    static nuint Code(MethodBase m)
    {
        if (m.IsAbstract || m.ContainsGenericParameters || m.DeclaringType is not { } owner) return 0;
        Type[] given = [.. owner.GetGenericArguments(), .. m.IsGenericMethod ? m.GetGenericArguments() : []];
        if (given.Length == 0) RuntimeHelpers.PrepareMethod(m.MethodHandle);
        else RuntimeHelpers.PrepareMethod(m.MethodHandle, given.Select(t => t.TypeHandle).ToArray());
        return (nuint)m.MethodHandle.GetFunctionPointer();
    }

    public nuint @internal(nuint method) => Try(() => Handles.Method(method) is { } m ? Engine.Code(m) : 0);

    public Opt<Given.Door> door(nuint method, Str* why)
    {
        var o = Out.Fresh();
        *why = default;
        try
        {
            if (Handles.Method(method) is not { } m) return default;
            return Doors.Of(m);
        }
        catch (Exception e)
        {
            *why = o.Text(e.Message);
            return default;
        }
    }

    public nuint invoke(nuint method, nuint @object, nuint* args, nuint* thrown)
    {
        *thrown = 0;
        try
        {
            if (Handles.Method(method) is not { } m || m.DeclaringType is not { } owner) return 0;
            var parameters = m.GetParameters();
            var given = new object?[parameters.Length];
            for (var i = 0; i < given.Length; i++) given[i] = Objects.Read(parameters[i].ParameterType, args[i]);
            var on = m.IsStatic ? null : Objects.Read(owner, @object);
            var result = m.Invoke(on, BindingFlags.DoNotWrapExceptions, null, given, null);
            for (var i = 0; i < given.Length; i++) if (parameters[i].ParameterType is { IsByRef: true } t) Objects.Write(t.GetElementType()!, args[i], given[i]);
            // What a method of a value's changed is in the box
            if (on != null && owner.IsValueType) Objects.Write(owner, @object, on);
            return Objects.Give(result is Pointer p ? (nint)Pointer.Unbox(p) : result);
        }
        catch (Exception e)
        {
            *thrown = Objects.Give(e);
            return 0;
        }
    }

    public nuint create(nuint type) => Try(() => Handles.Type(type) is { } t ? Objects.Give(RuntimeHelpers.GetUninitializedObject(t)) : 0);

    public nuint createArray(nuint type, uint count) => Try(() => Handles.Type(type) is { } t ? Objects.Give(Array.CreateInstance(t, (int)count)) : 0);

    public bool setItem(nuint array, uint index, nuint value) => Try(() =>
    {
        var to = (Array)Objects.At(array)!;
        to.SetValue(Objects.Read(to.GetType().GetElementType()!, value), (int)index);
        return true;
    });

    public nuint text(Str text) => Objects.Give(text.ToString());

    public nuint hold(nuint @object) => Objects.Hold(@object);

    public nuint held(nuint handle) => Objects.Held(handle);

    public void release(nuint handle) => Objects.Release(handle);

    public nuint loadPlugin(Str path, Str* why)
    {
        try
        {
            *why = default;
            return Plugins.Load(path.ToString());
        }
        catch (Exception e)
        {
            *why = Out.Fresh().Text(e is ReflectionTypeLoadException { LoaderExceptions: [{ } first, ..] } ? first.Message : e.Message);
            return 0;
        }
    }

    public nuint pluginExport(nuint plugin, Str name) => Plugins.Export(plugin, name.ToString());

    public bool unloadPlugin(nuint plugin) => Plugins.Unload(plugin);

    public nuint typeObject(nuint type) => Try(() => Objects.Give(Handles.Type(type)));

    public nuint gcTarget(nuint handle) => Try(() => Objects.Give(GCHandle.FromIntPtr((nint)handle).Target));

    public void gcFree(nuint handle) => Try(() =>
    {
        GCHandle.FromIntPtr((nint)handle).Free();
        return true;
    });
}
