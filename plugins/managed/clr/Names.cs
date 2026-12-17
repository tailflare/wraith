// Types' names, as Mono gives them, and what kind of type one is, as ECMA-335 numbers them.

using System;
using System.Linq;

namespace Wraith.Clr;

static class Names
{
    /// Like `Game.Player.Stats[]` or `System.Collections.Generic.List<System.Int32>`.
    public static string Full(Type t)
    {
        if (t.IsByRef) return Full(t.GetElementType()!) + "&";
        if (t.IsPointer) return Full(t.GetElementType()!) + "*";
        if (t.IsArray) return $"{Full(t.GetElementType()!)}[{new string(',', t.GetArrayRank() - 1)}]";
        if (t.IsGenericParameter) return t.Name;
        if (t.IsFunctionPointer) return "System.IntPtr";
        var name = t.Name.Split('`')[0];
        if (t.IsNested) name = $"{Full(t.DeclaringType!)}.{name}";
        else if (!string.IsNullOrEmpty(t.Namespace)) name = $"{t.Namespace}.{name}";
        if (!t.IsConstructedGenericType) return name;
        // A nested type's arguments start with its parent's
        var given = t.GetGenericArguments().Skip(t.DeclaringType?.GetGenericArguments().Length ?? 0).ToArray();
        return given.Length == 0 ? name : $"{name}<{string.Join(", ", given.Select(Full))}>";
    }

    public static byte Kind(Type t)
    {
        if (t.IsByRef) return 0x10;
        if (t.IsPointer) return 0x0f;
        if (t.IsFunctionPointer) return 0x1b;
        if (t.IsArray) return t.IsSZArray ? (byte)0x1d : (byte)0x14;
        if (t.IsGenericParameter) return t.DeclaringMethod != null ? (byte)0x1e : (byte)0x13;
        if (t == typeof(void)) return 0x01;
        if (t == typeof(string)) return 0x0e;
        if (t == typeof(object)) return 0x1c;
        if (t == typeof(nint)) return 0x18;
        if (t == typeof(nuint)) return 0x19;
        if (t.IsPrimitive)
        {
            // In the same order
            var code = Type.GetTypeCode(t);
            if (code is >= TypeCode.Boolean and <= TypeCode.Double) return (byte)(0x02 + (code - TypeCode.Boolean));
        }
        if (t.IsConstructedGenericType) return 0x15;
        return t.IsValueType ? (byte)0x11 : (byte)0x12;
    }
}
