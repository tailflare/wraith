// .NET plugins, each in its own unloadable context that looks in its own folder first. Files are read whole so they can be rebuilt while in use.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Wraith.Clr;

static class Plugins
{
    static readonly object gate = new();
    static readonly Dictionary<nuint, Context> loaded = [];
    static nuint last;

    /// Throws if it can't be.
    public static nuint Load(string path)
    {
        lock (gate)
        {
            loaded[++last] = new Context(path);
            return last;
        }
    }

    /// 0 if it has none of that name.
    public static nuint Export(nuint plugin, string name)
    {
        lock (gate) return loaded.TryGetValue(plugin, out var context) && context.Exports.TryGetValue(name, out var at) ? at : 0;
    }

    /// Whether all of it's gone.
    public static bool Unload(nuint plugin)
    {
        var context = Let(plugin);
        for (var i = 0; i < 10 && context.IsAlive; i++)
        {
            GC.Collect();
            GC.WaitForPendingFinalizers();
        }
        return !context.IsAlive;
    }

    /// On its own, so nothing of it's left on the stack.
    [MethodImpl(MethodImplOptions.NoInlining)]
    static WeakReference Let(nuint plugin)
    {
        lock (gate)
        {
            if (!loaded.Remove(plugin, out var context)) return new(null);
            context.Exports.Clear();
            context.Unload();
            return new(context, trackResurrection: true);
        }
    }

    /// Whether it belongs to a plugin, or a context it made, instead of the game.
    public static bool Has(Assembly a) => AssemblyLoadContext.GetLoadContext(a) is { } context && (context is Context || AssemblyLoadContext.GetLoadContext(context.GetType().Assembly) is Context);

    sealed class Context : AssemblyLoadContext
    {
        readonly string folder;

        public readonly Dictionary<string, nuint> Exports = [];

        public Context(string path) : base(Path.GetFileNameWithoutExtension(path), isCollectible: true)
        {
            folder = Path.GetDirectoryName(Path.GetFullPath(path))!;
            try
            {
                foreach (var m in Read(path).GetTypes().SelectMany(t => t.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.DeclaredOnly)))
                    if (m.GetCustomAttribute<UnmanagedCallersOnlyAttribute>()?.EntryPoint is { } name) Exports[name] = (nuint)(nint)m.MethodHandle.GetFunctionPointer();
            }
            catch
            {
                Unload();
                throw;
            }
        }

        Assembly Read(string path)
        {
            var symbols = Path.ChangeExtension(path, ".pdb");
            using var code = new MemoryStream(File.ReadAllBytes(path));
            using var names = File.Exists(symbols) ? new MemoryStream(File.ReadAllBytes(symbols)) : null;
            return LoadFromStream(code, names);
        }

        protected override Assembly? Load(AssemblyName name)
        {
            var path = Path.Combine(folder, name.CultureName ?? "", name.Name + ".dll");
            return File.Exists(path) ? Read(path) : null;
        }

        protected override nint LoadUnmanagedDll(string name)
        {
            foreach (var file in new[] { name, name + ".dll" })
            {
                var path = Path.Combine(folder, file);
                if (File.Exists(path)) return LoadUnmanagedDllFromPath(path);
            }
            return 0;
        }
    }
}
