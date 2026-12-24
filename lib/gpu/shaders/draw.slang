// What every backend draws with. `zig build shaders` compiles it.

#include "shaders.gen.slang"

using namespace Wraith.Gpu.Shaders;

[[vk::push_constant]]
ConstantBuffer<Frame> frame : register(b0);

[[vk::binding(1)]]
Texture2D tex : register(t0);
[[vk::binding(2)]]
SamplerState smp : register(s0);

struct VsIn
{
    float2 pos : POSITION;
    float2 uv : TEXCOORD0;
    float4 col : COLOR0;
};

struct PsIn
{
    float4 pos : SV_POSITION;
    float4 col : COLOR0;
    float2 uv : TEXCOORD0;
};

float3 toLinear(float3 c)
{
    return select(c <= 0.04045, c / 12.92, pow((c + 0.055) / 1.055, 2.4));
}

// ST 2084, from nits / 10000
float3 pq(float3 n)
{
    float3 y = pow(max(n, 0.0), 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * y) / (1.0 + 18.6875 * y), 78.84375);
}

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
PsIn vsList(VsIn i)
{
    PsIn o;
    o.pos = float4(i.pos * frame.scale + frame.offset, 0, 1);
    o.col = i.col;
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

// A game's frame as sRGB, for `Live`. `frame.output` is its encoding, and `frame.white` its SDR white

float3 fromPq(float3 c)
{
    float3 e = pow(saturate(c), 1.0 / 78.84375);
    return pow(max(e - 0.8359375, 0.0) / (18.8515625 - 18.6875 * e), 1.0 / 0.1593017578125);
}

float3 toSrgb(float3 c)
{
    return select(c <= 0.0031308, c * 12.92, 1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055);
}

// One triangle over all of the target
[shader("vertex")]
PsIn vsWhole(uint i : SV_VertexID)
{
    PsIn o;
    o.uv = float2(i == 1 ? 2 : 0, i == 2 ? 2 : 0);
    o.pos = float4(o.uv.x * 2 - 1, 1 - o.uv.y * 2, 0, 1);
    o.col = 1;
    return o;
}

// For marking what's drawn
[shader("pixel")]
float4 psFlat() : SV_Target
{
    return float4(1, 0, 1, 1);
}

[shader("pixel")]
float4 psLive(PsIn i) : SV_Target
{
    float3 c = tex.Sample(smp, i.uv).rgb;
    if (frame.output == Output.srgb)
        return float4(c, 1);
    if (frame.output == Output.hdr10)
    {
        float3x3 to709 = float3x3(1.660491, -0.587641, -0.072850, -0.124550, 1.132900, -0.008349, -0.018151, -0.100579, 1.118730);
        c = mul(to709, fromPq(c)) * (10000.0 / 80.0);
    }
    c = max(c * (80.0 / frame.white), 0.0);
    // By one curve for all three, so what colour it is stays
    const float knee = 0.8;
    float brightest = max(c.r, max(c.g, c.b));
    if (brightest > knee)
    {
        float over = brightest - knee;
        c *= (knee + (1.0 - knee) * over / (over + 1.0 - knee)) / brightest;
    }
    return float4(toSrgb(c), 1);
}
