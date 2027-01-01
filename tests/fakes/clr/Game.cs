// `csharp.zig`'s game in C#. Calls its engine through a table, like Unity's on CoreCLR.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Game
{
    public enum Kind { Walker = 1, Flyer = 2 }

    public struct Spot
    {
        public float x, y;

        public float Sum() => x + y;
    }

    public struct Box
    {
        public Spot at, to;
        public int id;
    }

    public struct Loot
    {
        public string name;
        public Kind kind;
        public Spot to;
        public int[] counts;
    }

    public class Order
    {
        public int amount = 5;
        public string note;
    }

    public static class Given
    {
        public static int Total(int[] counts) => System.Linq.Enumerable.Sum(counts);

        public static string Join(string[] words) => string.Join(" ", words);

        public static float Last(Spot[] spots) => spots[^1].y;

        public static string Loot(Loot loot) => $"{loot.name ?? "null"} {(int)loot.kind} {loot.to.y} {(loot.counts == null ? -1 : Total(loot.counts))}";

        public static string Order(Order order) => $"{order.amount} {order.note ?? "null"}";

        public static string Any(object any) => any == null ? "null" : any.GetType().Name;

        public static int Letter(char letter) => letter;
    }

    public static class Shelf<T>
    {
        public static string Holds() => typeof(T).Name;
    }

    public abstract class Thing
    {
        public abstract void Think();
    }

    // Must match `csharp.zig` after the object header
    [StructLayout(LayoutKind.Explicit)]
    public class Player
    {
        const int Word =
#if SKRY_X86
            4;
#else
            8;
#endif

        public static int count = 3;
        public static Player first;
        public const int Most = 100;
        [FieldOffset(Word)] public int health;
        [FieldOffset(Word + 4)] public float speed;
        [FieldOffset(Word + 8)] public string name;
        [FieldOffset(2 * Word + 8)] public Player[] rivals;
        [FieldOffset(3 * Word + 8)] public Kind kind;
        [FieldOffset(3 * Word + 12)] public Spot at;

        public Player(string name)
        {
            this.name = name;
            // Scripts use its address
            PinnedGCHandle<Player>.ToIntPtr(new(this));
        }

        public static Player Spawn(int health) => new(null) { health = health };

        [MethodImpl(MethodImplOptions.NoInlining)]
        public int Heal(float amount) => health += (int)amount;

        public string Heal(int amount, string by)
        {
            health += amount;
            return by;
        }

        public virtual string get_Name() => name;

        [MethodImpl(MethodImplOptions.NoInlining)]
        public virtual int Rank(int more) => health + more;

        [MethodImpl(MethodImplOptions.NoInlining)]
        public void Fail() => throw new Exception("out of mana");

        public Spot Move(Spot to)
        {
            var old = at;
            at = to;
            return old;
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        public Box Grow(Box box, float by)
        {
            box.to.x += by;
            box.id = health;
            return box;
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        public static Spot Swap(Spot spot, bool flip) => flip ? new() { x = spot.y, y = spot.x } : spot;

        public static int Twice(Player of) => 2 * of.health;

        /// A GC handle on it, the game's.
        public static long Handle(Player of) => GCHandle.ToIntPtr(GCHandle.Alloc(of)).ToInt64();

        public static class Stats
        {
            public static int kills = 7;
        }
    }

    public class Boss : Player
    {
        public Boss() : base(null) => health = 1000;

        public override string get_Name() => "the boss";
    }

    /// The game's own calls, for hooks to catch.
    public static class Round
    {
        /// How many of `times` heals gave `wanted`.
        public static int Heals(Player p, int times, int wanted)
        {
            var got = 0;
            for (var i = 0; i < times; i++) if (p.Heal(0) == wanted) got++;
            return got;
        }

        public static int Ranks(Player p, int times, int wanted)
        {
            var got = 0;
            for (var i = 0; i < times; i++) if (p.Rank(i) == wanted + i) got++;
            return got;
        }

        public static string Structs(Player p)
        {
            var box = p.Grow(new() { at = new() { x = 1, y = 2 }, to = new() { x = 3, y = 4 } }, 0.5f);
            var spot = Player.Swap(box.to, true);
            return $"{box.at.x} {box.at.y} {box.to.x} {box.to.y} {box.id == p.health} {spot.x} {spot.y}";
        }

        /// What was thrown past it.
        public static string Fails(Player p)
        {
            try
            {
                p.Fail();
                return "nothing";
            }
            catch (Exception e)
            {
                return e.Message;
            }
        }

        public static void Collect() => GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, true, true);
    }

    static unsafe class Exports
    {
        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
        static void Start() => Assembly_CSharp_BindingsFunctionPointers.Fill();
    }
}

namespace UnityEngine
{
    public static unsafe class Time
    {
        public static float get_deltaTime() => Assembly_CSharp_BindingsFunctionPointers._functionPtrs->get_deltaTime_method_ptr();

        public static void setLayer(int layer, float scale) => Assembly_CSharp_BindingsFunctionPointers._functionPtrs->setLayer_method_ptr(layer, scale);

        // The IL doesn't name the field, so it's found by name
        public static int get_frameCount() => (int)Assembly_CSharp_BindingsFunctionPointers.FrameCount();
    }
}

static unsafe class Assembly_CSharp_BindingsFunctionPointers
{
    internal struct NativeFunctionPtrs
    {
        public delegate* unmanaged[Cdecl]<int, float, void> setLayer_method_ptr;
        public delegate* unmanaged[Cdecl]<float> get_deltaTime_method_ptr;
        public delegate* unmanaged[Cdecl]<nint> get_frameCount_method_ptr;
    }

    internal static NativeFunctionPtrs* _functionPtrs;

    internal static void Fill()
    {
        _functionPtrs = (NativeFunctionPtrs*)NativeMemory.Alloc((nuint)sizeof(NativeFunctionPtrs));
        _functionPtrs->setLayer_method_ptr = &SetLayer;
        _functionPtrs->get_deltaTime_method_ptr = &DeltaTime;
        _functionPtrs->get_frameCount_method_ptr = &Frames;
    }

    internal static nint FrameCount() => _functionPtrs->get_frameCount_method_ptr();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    static void SetLayer(int layer, float scale) { }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    static float DeltaTime() => 0.25f;

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    static nint Frames() => 12;
}
