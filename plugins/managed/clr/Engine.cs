// Unity's engine calls. On CoreCLR they aren't `extern`, but go through a table in each module: `UnityEngine_CoreModule_BindingsFunctionPointers._functionPtrs`.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;

namespace Wraith.Clr;

static unsafe class Engine
{
    const BindingFlags All = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance;

    /// The engine's code for `m`, or 0 if it has none.
    public static nuint Code(MethodBase m)
    {
        var module = string.Concat((m.Module.Assembly.GetName().Name ?? "").Select(c => char.IsAsciiLetterOrDigit(c) ? c : '_'));
        var table = m.Module.Assembly.GetType($"{module}_BindingsFunctionPointers");
        if (table?.GetField("_functionPtrs", All) is not { IsStatic: true } pointers) return 0;
        if (table.GetNestedType("NativeFunctionPtrs", All) is not { } functions) return 0;
        // Methods of different classes share names, so identify it by what it uses, else by its name alone
        var name = $"{m.Name}_method_ptr";
        if ((Fields(m).FirstOrDefault(x => x.DeclaringType == functions && x.Name == name) ?? functions.GetField(name, All)) is not { } field) return 0;
        var at = Statics.Place(pointers);
        var first = at == 0 ? 0 : *(nuint*)at;
        // It isn't an object, so has no `MethodTable` first
        return first == 0 ? 0 : *(nuint*)(first + Layout.Offset(Handles.Of(field)) - (nuint)sizeof(nint));
    }

    /// Each field `m`'s code uses.
    static IEnumerable<FieldInfo> Fields(MethodBase m)
    {
        if (m.GetMethodBody()?.GetILAsByteArray() is not { } il) yield break;
        for (var i = 0; i < il.Length;)
        {
            int code = il[i++];
            if (code == 0xfe && i < il.Length) code = code << 8 | il[i++];
            if (!opCodes.TryGetValue((short)code, out var op)) yield break;
            if (op.OperandType == OperandType.InlineField && i + 4 <= il.Length && Field(m, BitConverter.ToInt32(il, i)) is { } f) yield return f;
            i += op.OperandType switch
            {
                OperandType.InlineNone => 0,
                OperandType.ShortInlineBrTarget or OperandType.ShortInlineI or OperandType.ShortInlineVar => 1,
                OperandType.InlineVar => 2,
                OperandType.InlineI8 or OperandType.InlineR => 8,
                OperandType.InlineSwitch when i + 4 <= il.Length => 4 + 4 * BitConverter.ToInt32(il, i),
                _ => 4,
            };
        }
    }

    static FieldInfo? Field(MethodBase m, int token)
    {
        try
        {
            return m.Module.ResolveField(token, m.DeclaringType?.GetGenericArguments(), m.IsGenericMethod ? m.GetGenericArguments() : null);
        }
        catch (Exception)
        {
            return null;
        }
    }

    static readonly Dictionary<short, OpCode> opCodes = typeof(OpCodes).GetFields().Select(f => (OpCode)f.GetValue(null)!).ToDictionary(o => o.Value);
}
