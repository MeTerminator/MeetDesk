#include "Bridge.h"
#include <arm_neon.h>
#include <sodium.h>
#include <stdlib.h>
#include <string.h>
#include <vpx/vp8dx.h>
#include <vpx/vpx_decoder.h>

int establish(const uint8_t *remote, uint32_t version, uint8_t *pk,
              uint8_t *box, uint8_t *tx, uint8_t *rx) {
  if (sodium_init() < 0)
    return -1;
  uint8_t sk[32], master[32], nonce[24] = {0}, transcript[81] = "rdkx-spl";
  crypto_box_keypair(pk, sk);
  randombytes_buf(master, 32);
  int result = crypto_box_easy(box, master, 32, nonce, remote, sk);
  sodium_memzero(sk, 32);
  // iOS arm64 is little endian, as are the version words and frame counters.
  memcpy(transcript + 9, &version, 4);
  transcript[13] = 1;
  memcpy(transcript + 17, pk, 32);
  memcpy(transcript + 49, remote, 32);
  for (int i = 1; i <= 2; i++) {
    transcript[8] = i;
    crypto_generichash(i == 1 ? tx : rx, 32, transcript, 81, master, 32);
  }
  sodium_memzero(master, 32);
  return result;
}
int cryptFrame(int encrypt, const uint8_t *key, uint64_t counter,
               const uint8_t *src, size_t size, uint8_t *dst) {
  uint8_t nonce[24] = {0};
  memcpy(nonce, &counter, 8);
  return encrypt ? crypto_secretbox_easy(dst, src, size, nonce, key)
                 : crypto_secretbox_open_easy(dst, src, size, nonce, key);
}
typedef struct {
  vpx_codec_ctx_t codec;
  CVPixelBufferPoolRef pool;
  int width, height, format;
} VPDecoder;

void *vpCreate(int vp9) {
  VPDecoder *ctx = calloc(1, sizeof(*ctx));
  vpx_codec_dec_cfg_t config = {.threads = 4};
  if (!ctx ||
      vpx_codec_dec_init(&ctx->codec, vp9 ? vpx_codec_vp9_dx() : vpx_codec_vp8_dx(),
                         &config, 0)) {
    free(ctx);
    return NULL;
  }
  return ctx;
}
void vpFree(void *opaque) {
  VPDecoder *ctx = opaque;
  if (ctx) {
    vpx_codec_destroy(&ctx->codec);
    if (ctx->pool) CVPixelBufferPoolRelease(ctx->pool);
    free(ctx);
  }
}

// Core Image can retain a previous picture beyond the next decode. The pool
// only recycles released buffers and is replaced when the size or range changes.
static CVPixelBufferRef vpBuffer(VPDecoder *ctx, int width, int height, int format) {
  if (ctx->pool && (ctx->width != width || ctx->height != height ||
                    ctx->format != format)) {
    CVPixelBufferPoolRelease(ctx->pool);
    ctx->pool = NULL;
  }
  if (!ctx->pool) {
    const void *keys[] = {kCVPixelBufferWidthKey, kCVPixelBufferHeightKey,
                          kCVPixelBufferPixelFormatTypeKey};
    const void *values[] = {CFNumberCreate(NULL, kCFNumberIntType, &width),
                            CFNumberCreate(NULL, kCFNumberIntType, &height),
                            CFNumberCreate(NULL, kCFNumberIntType, &format)};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, values, 3,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CVPixelBufferPoolCreate(NULL, NULL, attrs, &ctx->pool);
    CFRelease(attrs);
    for (int i = 0; i < 3; ++i) CFRelease(values[i]);
    ctx->width = width;
    ctx->height = height;
    ctx->format = format;
  }
  CVPixelBufferRef buf = NULL;
  if (ctx->pool && !CVPixelBufferPoolCreatePixelBuffer(NULL, ctx->pool, &buf))
    return buf;
  if (CVPixelBufferCreate(NULL, width, height, format, NULL, &buf))
    return NULL;
  return buf;
}

static CFStringRef vpMatrix(vpx_color_space_t space) {
  switch (space) {
  case VPX_CS_BT_601:
  case VPX_CS_SMPTE_170:
    return kCVImageBufferYCbCrMatrix_ITU_R_601_4;
  case VPX_CS_BT_709:
    return kCVImageBufferYCbCrMatrix_ITU_R_709_2;
  case VPX_CS_SMPTE_240:
    return kCVImageBufferYCbCrMatrix_SMPTE_240M_1995;
  case VPX_CS_BT_2020:
    return kCVImageBufferYCbCrMatrix_ITU_R_2020;
  default:
    return NULL;
  }
}

CVPixelBufferRef vpDecode(void *opaque, const uint8_t *data, size_t len) {
  VPDecoder *ctx = opaque;
  if (!ctx || !len || vpx_codec_decode(&ctx->codec, data, (unsigned)len, NULL, 0))
    return NULL;
  vpx_codec_iter_t iter = NULL;
  vpx_image_t *img = vpx_codec_get_frame(&ctx->codec, &iter);
  if (!img || img->fmt != VPX_IMG_FMT_I420 || !img->d_w || !img->d_h ||
      img->d_w > 8192 || img->d_h > 8192)
    return NULL;
  int format = img->range == VPX_CR_FULL_RANGE
                   ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                   : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
  CVPixelBufferRef buf = vpBuffer(ctx, img->d_w, img->d_h, format);
  if (!buf) return NULL;
  // A new keyframe can change the matrix without changing the NV12 layout.
  CFStringRef matrix = vpMatrix(img->cs);
  if (matrix)
    CVBufferSetAttachment(buf, kCVImageBufferYCbCrMatrixKey, matrix,
                          kCVAttachmentMode_ShouldPropagate);
  else
    CVBufferRemoveAttachment(buf, kCVImageBufferYCbCrMatrixKey);
  if (CVPixelBufferLockBaseAddress(buf, 0)) {
    CVPixelBufferRelease(buf);
    return NULL;
  }
  uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(buf, 0);
  size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0);
  for (size_t y = 0; y < img->d_h; y++)
    memcpy(luma + y * yStride, img->planes[0] + y * img->stride[0], img->d_w);
  uint8_t *chroma = CVPixelBufferGetBaseAddressOfPlane(buf, 1);
  size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1);
  size_t width = (img->d_w + 1) / 2;
  for (size_t y = 0; y < (img->d_h + 1) / 2; y++) {
    uint8_t *uv = chroma + y * uvStride;
    const uint8_t *u = img->planes[1] + y * img->stride[1];
    const uint8_t *v = img->planes[2] + y * img->stride[2];
    // Interleave I420 into NV12 without reading past a partial final vector.
    size_t x = 0;
    for (; x + 16 <= width; x += 16) {
      uint8x16x2_t pair = {{vld1q_u8(u + x), vld1q_u8(v + x)}};
      vst2q_u8(uv + 2 * x, pair);
    }
    for (; x < width; x++) {
      uv[2 * x] = u[x];
      uv[2 * x + 1] = v[x];
    }
  }
  CVPixelBufferUnlockBaseAddress(buf, 0);
  return buf;
}

CMVideoFormatDescriptionRef annexFormat(const uint8_t *sets, size_t vps,
                                        size_t sps, size_t pps) {
  const uint8_t *parts[] = {sets, sets + vps, sets + vps + sps};
  size_t lengths[] = {vps, sps, pps};
  CMVideoFormatDescriptionRef format = NULL;
  if (vps)
    CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 3, parts, lengths,
                                                        4, NULL, &format);
  else
    CMVideoFormatDescriptionCreateFromH264ParameterSets(
        NULL, 2, parts + 1, lengths + 1, 4, &format);
  return format;
}
// Retain the length-prefixed sample exactly when Core Media acquires it.
// It may outlive the caller's Swift Data, including during decoder teardown.
static void *retainSample(void *context, size_t size) {
  CFDataRef data = context;
  if ((size_t)CFDataGetLength(data) != size)
    return NULL;
  CFRetain(data);
  return (void *)CFDataGetBytePtr(data);
}

static void releaseSample(void *context, void *bytes, size_t size) {
  CFRelease(context);
}

CMBlockBufferRef annexBlock(CFDataRef data) {
  size_t size = CFDataGetLength(data);
  if (!size)
    return NULL;
  CMBlockBufferCustomBlockSource source = {0};
  source.version = kCMBlockBufferCustomBlockSourceVersion;
  source.AllocateBlock = retainSample;
  source.FreeBlock = releaseSample;
  source.refCon = (void *)data;
  CMBlockBufferRef block = NULL;
  if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, size, NULL, &source, 0, size,
                                         kCMBlockBufferAssureMemoryNowFlag, &block))
    return NULL;
  return block;
}

CVPixelBufferRef annexDecode(VTDecompressionSessionRef session,
                             CMVideoFormatDescriptionRef format,
                             CFDataRef data, OSStatus *result) {
  *result = noErr;
  CMBlockBufferRef block = annexBlock(data);
  if (!block)
    return NULL;
  size_t size = CMBlockBufferGetDataLength(block);
  CMSampleBufferRef sample = NULL;
  __block CVPixelBufferRef output = NULL;
  if (!CMSampleBufferCreateReady(NULL, block, format, 1, 0, NULL, 1, &size,
                                 &sample)) {
    // Synchronous decode. Neither asynchronous decompression nor temporal
    // reordering is enabled.
    OSStatus submitted = VTDecompressionSessionDecodeFrameWithOutputHandler(
        session, sample, 0, NULL,
        ^(OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef image,
          CMTime pts, CMTime duration) {
          *result = status;
          if (status == noErr && image) {
            if (output)
              CVPixelBufferRelease(output);
            output = CVPixelBufferRetain(image);
          }
        });
    if (submitted != noErr) *result = submitted;
    CFRelease(sample);
  }
  CFRelease(block);
  return output;
}
