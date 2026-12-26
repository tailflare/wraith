// What the rest share: `shared.skry`, color encoding, and a triangle over all of a target.

#pragma once

#include "shaders.gen.slang"

using namespace Wraith.Gpu.Shaders;

float3 toLinear(float3 c)
{
    return select(c <= 0.04045, c / 12.92, pow((c + 0.055) / 1.055, 2.4));
}

float3 toSrgb(float3 c)
{
    return select(c <= 0.0031308, c * 12.92, 1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055);
}

// ST 2084, from nits / 10000
float3 pq(float3 n)
{
    float3 y = pow(max(n, 0.0), 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * y) / (1.0 + 18.6875 * y), 78.84375);
}

float3 fromPq(float3 c)
{
    float3 e = pow(saturate(c), 1.0 / 78.84375);
    return pow(max(e - 0.8359375, 0.0) / (18.8515625 - 18.6875 * e), 1.0 / 0.1593017578125);
}

// Linear, with what's brighter than white brought under it, by one curve so its hue stays
float3 toneMapped(float3 c)
{
    const float knee = 0.8;
    float brightest = max(c.r, max(c.g, c.b));
    if (brightest <= knee)
        return c;
    float over = brightest - knee;
    return c * ((knee + (1.0 - knee) * over / (over + 1.0 - knee)) / brightest);
}

// What pixel shaders are given
struct PsIn
{
    float4 pos : SV_POSITION;
    float4 col : COLOR0;
    float2 uv : TEXCOORD0;
};

// One triangle over all of the target
[shader("vertex")]
PsIn vsWhole(uint i : SV_VertexID)
{
    PsIn o;
    o.uv = float2(i == 1 ? 2 : 0, i == 2 ? 2 : 0);
    float y = 1 - o.uv.y * 2;
    // Its clip space has y down
    __target_switch
    {
    case spirv: y = -y; break;
    default: break;
    }
    o.pos = float4(o.uv.x * 2 - 1, y, 0, 1);
    o.col = 1;
    return o;
}
