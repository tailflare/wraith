// Lists of the draws that wrote each block of pixels and each tile of blocks, the last first. `Lists.zig` lays them out

#include "shared.slang"

static const uint2 tile = uint2(tileWidth, tileHeight);

[[vk::binding(0)]]
ConstantBuffer<Lists> lists : register(b0);

#if defined(CHANNEL)
typealias Picture = Texture2D<float4>;
#elif defined(SAMPLED)
typealias Picture = Texture2DMSArray<float>;
#else
typealias Picture = Texture2DArray<float>;
#endif

[[vk::binding(1)]]
Picture drawn : register(t0);
#ifdef DEPTH
[[vk::binding(2)]]
Picture before : register(t1);
#endif

// Any of its words
[[vk::binding(3)]]
RWTexture2D<uint> into : register(u0);

groupshared uint not_full;

#ifdef SAMPLED
bool isWritten(int3 at, uint s)
{
#ifdef DEPTH
    return drawn.Load(at, s) != before.Load(at, s);
#else
    return drawn.Load(at, s) < 0.5;
#endif
}
#else
bool isWritten(int4 at)
{
#if defined(DEPTH)
    return drawn.Load(at) != before.Load(at);
#elif defined(CHANNEL)
    // Less than 1 if any of its samples were
    return drawn.Load(at.xyw)[lists.channel] < 1;
#else
    return drawn.Load(at) < 0.5;
#endif
}
#endif

uint2 place(uint word)
{
    return uint2(word % listsAcross, word / listsAcross);
}

void add(uint head, uint bits)
{
    uint i;
    InterlockedAdd(into[uint2(0, 0)], 1, i);
    if (i >= lists.room)
        return;
    uint next;
    InterlockedExchange(into[place(head)], i + 1, next);
    uint first = lists.entries + i * 3;
    into[place(first)] = next;
    into[place(first + 1)] = bits;
    into[place(first + 2)] = lists.draw;
}

// Adds a draw to the lists of the blocks it wrote, or of the whole tile. It wrote where `drawn` is 0, or `DEPTH` isn't as in `before`
[shader("compute")]
[numthreads(tileWidth, tileHeight, 1)]
void csSpots(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint n : SV_GroupIndex)
{
    if (n == 0)
        not_full = 0;
    GroupMemoryBarrierWithGroupSync();
    uint bits = 0;
    bool is_full = true;
    for (uint i = 0; i < 32; i++)
    {
        uint2 at = id.xy * block + uint2(i % block.x, i / block.x);
        if (any(at >= uint2(lists.width, lists.height)))
            continue;
#ifdef SAMPLED
        // Any of its samples
        bool is_written = false;
        for (uint s = 0; s < lists.samples; s++)
            is_written = is_written || isWritten(int3(at, 0), s);
#else
        bool is_written = isWritten(int4(at, 0, 0));
#endif
        if (is_written)
            bits |= 1u << i;
        else
            is_full = false;
    }
    if (!is_full)
        InterlockedOr(not_full, 1);
    GroupMemoryBarrierWithGroupSync();
    if (not_full == 0)
    {
        if (n == 0)
            add(lists.tiles + group.y * lists.across + group.x, 0xFFFFFFFFu);
    }
    else if (bits != 0)
        add(lists.blocks + id.y * lists.across * tile.x + id.x, bits);
}
