// Pictures of shared textures, on our device. `TEXEL` is what one's read as, `SAMPLED` for one with samples.

#include "shared.slang"

#ifndef TEXEL
#define TEXEL float4
#endif

ConstantBuffer<Plain> plain : register(b0);

#ifdef SAMPLED
Texture2DMS<TEXEL> from : register(t0);
#else
Texture2D<TEXEL> from : register(t0);
#endif

float4 unpacked(float4 c)
{
    return plain.unpack == Unpack.depth16 ? float4(dot(round(c.rg * 255.0), float2(256, 1)) / 65535.0, 0, 0, 1) : c;
}

float4 unpacked(int4 c) { return float4(c); }

float4 unpacked(uint4 c)
{
    uint2 halves = uint2(c.x | c.y << 16, c.z | c.w << 16);
    switch (plain.unpack)
    {
    case Unpack.depth24: return float4(float(c.x & 0xFFFFFFu) / 16777215.0, 0, 0, 1);
    case Unpack.rg32Float: return float4(asfloat(halves), 0, 1);
    case Unpack.rg32Uint: return float4(float2(halves), 0, 1);
    case Unpack.rg32Sint: return float4(float2(asint(halves)), 0, 1);
    case Unpack.b5g6r5: return float4(float(c.x >> 11) / 31.0, float(c.x >> 5 & 63) / 63.0, float(c.x & 31) / 31.0, 1);
    case Unpack.b5g5r5a1: return float4(float3(uint3(c.x >> 10, c.x >> 5, c.x) & 31) / 31.0, float(c.x >> 15));
    case Unpack.b4g4r4a4: return float4(uint4(c.x >> 8, c.x >> 4, c.x, c.x >> 12) & 15) / 15.0;
    case Unpack.a8: return float4(0, 0, 0, float(c.x) / 255.0);
    case Unpack.xrBias: return float4((float3(c.rgb) - 384.0) / 510.0, float(c.a) / 3.0);
    default: return float4(c);
    }
}

// All of one as it is, in a texture of ours as big
[shader("pixel")]
float4 psPlain(PsIn i) : SV_Target
{
    int2 at = int2(i.pos.xy);
#ifdef SAMPLED
    float4 sum = 0;
    for (uint n = 0; n < plain.samples; n++)
        sum += unpacked(from.Load(at, n));
    return sum / float(plain.samples);
#else
    if (plain.unpack == Unpack.rgb32Float || plain.unpack == Unpack.rgb32Whole)
    {
        TEXEL r = from.Load(int3(at.x * 3, at.y, 0));
        TEXEL g = from.Load(int3(at.x * 3 + 1, at.y, 0));
        TEXEL b = from.Load(int3(at.x * 3 + 2, at.y, 0));
        return float4(plain.unpack == Unpack.rgb32Float ? asfloat(uint3(uint(r.x), uint(g.x), uint(b.x))) : float3(float(r.x), float(g.x), float(b.x)), 1);
    }
    if (plain.unpack == Unpack.rgbg || plain.unpack == Unpack.grgb)
    {
        uint two = uint(from.Load(int3(at.x >> 1, at.y, 0)).x);
        float4 c = float4(uint4(two, two >> 8, two >> 16, two >> 24) & 255) / 255.0;
        if (plain.unpack == Unpack.grgb)
            c = c.yxwz;
        return float4(c.x, (at.x & 1) != 0 ? c.w : c.y, c.z, 1);
    }
    return unpacked(from.Load(int3(at, 0)));
#endif
}

#ifndef SAMPLED
// Two texels of 16 bits a channel, as one of 32
[shader("pixel")]
uint4 psJoin(PsIn i) : SV_Target
{
    int3 at = int3(int(i.pos.x) * 2, int(i.pos.y), 0);
    uint4 a = uint4(from.Load(at));
    uint4 b = uint4(from.Load(at + int3(1, 0, 0)));
    return uint4(a.xz | a.yw << 16, b.xz | b.yw << 16);
}
#endif

ConstantBuffer<Look> look : register(b1);

// From `psPlain`
Texture2D tex : register(t1);

// From `csRanges`
StructuredBuffer<Range> ranges : register(t2);
RWStructuredBuffer<Range> ranging : register(u0);

// In the same order as the floats are
uint ordered(float x)
{
    uint u = asuint(x);
    return (u & 0x80000000u) != 0 ? ~u : u | 0x80000000u;
}

// As `ordered`, back
float unordered(uint x)
{
    return asfloat((x & 0x80000000u) != 0 ? x & 0x7FFFFFFFu : ~x);
}

// The average of what's under a pixel
float4 under(float2 pos)
{
    float4 sum = 0;
    for (uint y = 0; y < look.points; y++)
        for (uint x = 0; x < look.points; x++)
        {
            float2 at = (floor(pos) + (float2(x, y) + 0.5) / float(look.points)) * look.size / look.to;
            float4 c = tex.Load(int3(int2(min(at, look.size - 1.0)), 0));
            // What isn't a number is black
            sum += select((asuint(c) & 0x7FFFFFFFu) > 0x7F800000u, 0.0, c);
        }
    return sum / float(look.points * look.points);
}

// A smaller one as it is
[shader("pixel")]
float4 psSmaller(PsIn i) : SV_Target { return under(i.pos.xy); }

[shader("pixel")]
float4 psLook(PsIn i) : SV_Target
{
    float2 at = i.pos.xy;
    if (look.flipped != 0)
        at.y = look.to.y - at.y;
    float4 c = under(at);
    bool is_light = look.output != Output.srgb && look.stretched == 0;
    if (look.grey != 0)
        c.rgb = look.grey == 2 ? c.aaa : c.rrr;
    if (look.stretched != 0)
    {
        uint first = look.grey == 2 ? 3 : 0;
        float least = unordered(ranges[first].least);
        float most = unordered(ranges[first].most);
        if (look.grey == 0)
        {
            least = min(least, min(unordered(ranges[1].least), unordered(ranges[2].least)));
            most = max(most, max(unordered(ranges[1].most), unordered(ranges[2].most)));
        }
        if (most > least)
            c.rgb = saturate((c.rgb - least) / (most - least));
    }
    if (is_light && look.output == Output.hdr10)
    {
        float3x3 to709 = float3x3(1.660491, -0.587641, -0.072850, -0.124550, 1.132900, -0.008349, -0.018151, -0.100579, 1.118730);
        c.rgb = mul(to709, fromPq(c.rgb)) * (10000.0 / 80.0);
    }
    if (is_light)
    {
        c.rgb = max(c.rgb * (80.0 / look.white) * look.bright, 0.0);
        c.rgb = toSrgb(look.clipped != 0 ? saturate(c.rgb) : toneMapped(c.rgb));
    }
    else if (look.bright != 1.0)
        c.rgb = toSrgb(toLinear(max(c.rgb, 0.0)) * look.bright);
    if (look.only >= 0)
        return float4(c[look.only].xxx, 1);
    return float4(c.rgb * look.channels.rgb, look.channels.a != 0 ? c.a : 1);
}

groupshared uint least[4];
groupshared uint most[4];

// The least of each channel, then the most, but for what isn't a number
[shader("compute")]
[numthreads(rangeThreads, rangeThreads, 1)]
void csRanges(uint3 id : SV_DispatchThreadID, uint n : SV_GroupIndex)
{
    if (n < 4)
    {
        least[n] = 0xFFFFFFFFu;
        most[n] = 0;
    }
    GroupMemoryBarrierWithGroupSync();
    uint2 size;
    tex.GetDimensions(size.x, size.y);
    if (all(id.xy < size))
    {
        float4 c = tex.Load(int3(id.xy, 0));
        for (uint i = 0; i < 4; i++)
        {
            // All its exponent's bits are set
            if ((asuint(c[i]) & 0x7F800000u) == 0x7F800000u)
                continue;
            InterlockedMin(least[i], ordered(c[i]));
            InterlockedMax(most[i], ordered(c[i]));
        }
    }
    GroupMemoryBarrierWithGroupSync();
    if (n < 4)
    {
        InterlockedMin(ranging[n].least, least[n]);
        InterlockedMax(ranging[n].most, most[n]);
    }
}

ConstantBuffer<Around> around : register(b2);
TextureCube sides : register(t3);
SamplerState smp : register(s0);

float3 wayOf(float3 d)
{
    return d.x * around.right.xyz + d.y * around.up.xyz + d.z * around.ahead.xyz;
}

// A whole cube, as `Cube.zig` finds what's under a pixel
[shader("pixel")]
float4 psAround(PsIn i) : SV_Target
{
    float2 at = around.first + i.pos.xy * around.each;
    float3 d = float3(at, 1);
    if (around.shape == CubeShape.unfolded)
    {
        float2 cell = floor(at);
        if (any(at < 0) || at.x >= 4 || at.y >= 3 || (cell.x != 1 && cell.y != 1))
            return 0;
        float2 uv = (at - cell) * 2 - 1;
        if (cell.y == 0) d = float3(uv.x, 1, uv.y);
        else if (cell.y == 2) d = float3(uv.x, -1, -uv.y);
        else if (cell.x == 0) d = float3(-1, -uv.y, uv.x);
        else if (cell.x == 1) d = float3(uv.x, -uv.y, 1);
        else if (cell.x == 2) d = float3(1, -uv.y, -uv.x);
        else d = float3(-uv.x, -uv.y, -1);
        return sides.SampleLevel(smp, wayOf(d), around.level);
    }
    float cover = 1;
    if (around.shape == CubeShape.ball)
    {
        float z = sqrt(saturate(1 - dot(at, at)));
        d = float3(2 * z * at, 1 - 2 * z * z);
        cover = saturate((1 - length(at)) / around.edge + 0.5);
    }
    float4 c = sides.Sample(smp, wayOf(d));
    return float4(c.rgb, c.a * cover);
}
