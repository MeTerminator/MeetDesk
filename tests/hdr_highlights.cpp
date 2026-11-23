#include "../vendor/sunshine/src_assets/windows/assets/shaders/directx/include/meetdesk_highlights.hlsl"
#include <cmath>
#include <cstdio>

int main() {
    float previous = 0.0f;
    for (int sample = 1; sample <= 10000; ++sample) {
        const float input = sample / 200.0f;
        const float output = input * MeetDeskHighlightScale(input);
        if (output < previous || output > 1.0f || (input <= 0.4f && output != input))
            return 1;
        previous = output;
    }
    // Leave distinct 8-bit codes between SDR white and a 1000-nit highlight.
    auto encode = [](float level) {
        return std::lround(255 * (1.055f * std::pow(level * MeetDeskHighlightScale(level), 1.0f/2.4f) - 0.055f));
    };
    const long paper = encode(1.0f), highlight = encode(1000.f / 203.f);
    std::printf("reference white %ld, highlight %ld\n", paper, highlight);
    return highlight - paper >= 20 && highlight < 255 ? 0 : 1;
}
