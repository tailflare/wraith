// For what D3D9 can't copy into a shared texture as it is. `FROM` is what it's in.

#include "shared.slang"

#ifndef FROM
#define FROM Texture2D
#define PLACE xy
#else
#define PLACE xyz
#endif

FROM tex : register(t0);
SamplerState smp : register(s0);

struct Place
{
    float4 pos : SV_Position;
    float4 at : TEXCOORD0;
};

[shader("vertex")]
Place vsCorner(Corner v)
{
    return { float4(v.pos, 1), v.at };
}

// A level, for a target as big
[shader("pixel")]
float4 psCopy(Place i) : SV_Target
{
    return tex.SampleLevel(smp, i.at.PLACE, i.at.w);
}
