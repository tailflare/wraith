// Results for native code, per thread and valid until its next call.

using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace Wraith.Clr;

sealed unsafe class Out
{
    const int Block = 64 << 10;

    [ThreadStatic] static Out? here;

    readonly List<(nint At, int Size)> blocks = [];
    int block, used;

    ~Out()
    {
        foreach (var (at, _) in blocks) NativeMemory.Free((void*)at);
    }

    /// This thread's, with what the last call gave gone.
    public static Out Fresh()
    {
        var o = here ??= new Out();
        // Long results aren't cached
        for (var i = o.blocks.Count - 1; i > 0; i--)
        {
            NativeMemory.Free((void*)o.blocks[i].At);
            o.blocks.RemoveAt(i);
        }
        o.block = o.used = 0;
        return o;
    }

    byte* Room(int size)
    {
        used = used + 7 & ~7;
        while (block < blocks.Count && used + size > blocks[block].Size)
        {
            block++;
            used = 0;
        }
        if (block == blocks.Count)
        {
            var most = Math.Max(size, Block);
            blocks.Add(((nint)NativeMemory.Alloc((nuint)most), most));
            used = 0;
        }
        var at = (byte*)blocks[block].At + used;
        used += size;
        return at;
    }

    public Skry.Str Text(string? text)
    {
        if (string.IsNullOrEmpty(text)) return default;
        var most = Encoding.UTF8.GetMaxByteCount(text.Length);
        var at = Room(most);
        var length = Encoding.UTF8.GetBytes(text, new Span<byte>(at, most));
        used -= most - length;
        return Skry.Str.Of(new ReadOnlySpan<byte>(at, length));
    }

    public Skry.Slice<T> List<T>(List<T> all) where T : unmanaged
    {
        if (all.Count == 0) return default;
        var at = (T*)Room(all.Count * sizeof(T));
        CollectionsMarshal.AsSpan(all).CopyTo(new Span<T>(at, all.Count));
        return Skry.Slice<T>.Of(at, all.Count);
    }
}
