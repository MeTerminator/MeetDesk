#include <CoreVideo/CoreVideo.h>
#include <opus/opus.h>
#include <stdint.h>
#include <zstd.h>
int establish(const uint8_t *remote, uint32_t version, uint8_t *pk,
              uint8_t *box, uint8_t *tx, uint8_t *rx);
int cryptFrame(int encrypt, const uint8_t *key, uint64_t counter,
               const uint8_t *src, size_t size, uint8_t *dst);
void *vpCreate(int vp9);
void vpFree(void *ctx);
CVPixelBufferRef vpDecode(void *ctx, const uint8_t *data,
                          size_t len) CF_RETURNS_RETAINED;
#include <VideoToolbox/VideoToolbox.h>
CMVideoFormatDescriptionRef annexFormat(const uint8_t *sets, size_t vps,
                                        size_t sps,
                                        size_t pps) CF_RETURNS_RETAINED;
CMBlockBufferRef annexBlock(CFDataRef data) CF_RETURNS_RETAINED;
CVPixelBufferRef annexDecode(VTDecompressionSessionRef session,
                             CMVideoFormatDescriptionRef format,
                             CFDataRef data, OSStatus *result) CF_RETURNS_RETAINED;
// The callback takes ownership of the malloc allocation even if it rejects the frame.
typedef int (^MDFrame)(uint8_t *ownedBytes, int len, int hevc, int tenBit, int fullChroma, int hdr,
                       int32_t number, uint16_t hostTenthsMs, int64_t assemblyUs);
typedef void (^MDRumble)(uint16_t player, uint16_t low, uint16_t high);
void mdRequestIDR(void);
int mdStart(const char *version, const char *gfe, const char *url, int modes,
            int w, int h, int fps, int rate, int profile, const uint8_t *key,
            const uint8_t *iv, MDFrame frame, MDRumble rumble, void (^ended)(int));
void mdStop(int started, int relayClosed);
void mdInterrupt(void);
void mdPad(short number, short active, int buttons, uint8_t lt, uint8_t rt, int16_t lx, int16_t ly,
           int16_t rx, int16_t ry);
int mdTouchSupported(void);
void mdTouch(uint8_t kind, uint32_t id, float x, float y, float pressure);
