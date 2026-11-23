// Shared by the D3D shader and the CPU capture path.
#ifdef __cplusplus
constexpr
#endif
/**
 * @brief Preserve RGB ratios while compressing HDR peaks into SDR headroom.
 * @param peak Brightest component relative to the compositor's SDR reference white.
 * @return Linear multiplier applied to all three components.
 */
float MeetDeskHighlightScale(float peak)
{
    if (peak <= 0.4f)
        return 1.0f;
    const float excess = peak - 0.4f;
    return (0.4f + 0.6f * excess / (0.6f + excess)) / peak;
}
