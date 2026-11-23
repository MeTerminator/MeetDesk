#include "include/common.hlsl"
#include "include/meetdesk_highlights.hlsl"

cbuffer sdr_white_cbuffer : register(b1)
{
    float sdrWhiteScale;
};

float3 CONVERT_FUNCTION(float3 input)
{
    if (sdrWhiteScale > 0.0)
    {
        // The HDR compositor scales SDR white above the nominal 80 nits.
        input = max(input / sdrWhiteScale, 0.0);
        // Compress highlights together to preserve their RGB ratios.
        float peak = max(max(input.r, input.g), input.b);
        input *= MeetDeskHighlightScale(peak);
    }
    return ApplySRGBCurve(saturate(input));
}
