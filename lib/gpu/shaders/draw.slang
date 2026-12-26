// What we draw on a game's frame: our UI, and what's marked.

#include "shared.slang"

[[vk::push_constant]]
ConstantBuffer<Frame> frame : register(b0);

[[vk::binding(1)]]
Texture2D tex : register(t0);
[[vk::binding(2)]]
SamplerState smp : register(s0);

// For targets blended in linear light, where much more shows through something dark
float alphaFor(float4 c)
{
    float dark = 1.0 - toLinear(1.0 - saturate(c.aaa)).x;
    return lerp(dark, c.a, saturate((max(c.r, max(c.g, c.b)) - 0.1) * 4.0));
}

// sRGB-encoded SDR to what the frame holds
float4 convert(float4 c)
{
    if (frame.output == Output.srgb)
        return c;
    float3 l = toLinear(saturate(c.rgb));
    if (frame.output == Output.linearRgb)
        return float4(l, alphaFor(c));
    l *= frame.white / 80.0;
    if (frame.output == Output.scRgb)
        return float4(l, alphaFor(c));
    float3x3 to2020 = float3x3(0.627404, 0.329283, 0.043313, 0.069097, 0.919540, 0.011362, 0.016391, 0.088013, 0.895595);
    return float4(pq(mul(to2020, l) * (80.0 / 10000.0)), c.a);
}

[shader("vertex")]
PsIn vsList(Vertex i)
{
    PsIn o;
    o.pos = float4(i.pos * frame.scale + frame.offset, 0, 1);
    o.col = i.color;
    o.uv = i.uv;
    return o;
}

[shader("pixel")]
float4 psList(PsIn i) : SV_Target
{
#ifndef SHARP_BY_SAMPLER
    if (frame.sharp != 0)
    {
        uint2 size;
        tex.GetDimensions(size.x, size.y);
        return convert(i.col * tex.Load(int3(clamp(int2(floor(i.uv * size)), 0, int2(size) - 1), 0)));
    }
#endif
    return convert(i.col * tex.Sample(smp, i.uv));
}

// For what's marked
[shader("pixel")]
float4 psFlat() : SV_Target
{
    return float4(1, 0, 1, 1);
}
