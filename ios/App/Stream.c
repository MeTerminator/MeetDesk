#include "Bridge.h"
#include <Block.h>
#include <Limelight.h>
#include <stdlib.h>
#include <string.h>

// All connection lifetimes are serialized by Moonlight.worker.
static MDFrame sink;
static void (^failure)(int);
static int hevc, tenBit, fullChroma;
static MDRumble motors;
static void rumble(uint16_t player,uint16_t low,uint16_t high) {
  if (motors) motors(player, low, high);
}
void mdRequestIDR(void) { LiRequestIdrFrame(); }
static void ended(int code) {
  if (failure)
    failure(code);
}
static int setup(int format, int w, int h, int rate, void *ctx, int flags) {
  tenBit = (format & VIDEO_FORMAT_MASK_10BIT) != 0;
  fullChroma = (format & VIDEO_FORMAT_MASK_YUV444) != 0;
  hevc = (format & VIDEO_FORMAT_MASK_H265) != 0;
  return 0;
}
static int submit(PDECODE_UNIT unit) {
  if (!sink || unit->fullLength < 1 || unit->fullLength > 16 * 1024 * 1024)
    return DR_NEED_IDR;
  uint8_t *buf = malloc(unit->fullLength);
  if (!buf)
    return DR_NEED_IDR;
  int n = 0;
  for (PLENTRY e = unit->bufferList; e; e = e->next) {
    if (!e->data || e->length < 0 || e->length > unit->fullLength - n) {
      free(buf);
      return DR_NEED_IDR;
    }
    memcpy(buf + n, e->data, e->length);
    n += e->length;
  }
  int64_t assemblyUs = unit->enqueueTimeUs >= unit->receiveTimeUs
                           ? (int64_t)(unit->enqueueTimeUs - unit->receiveTimeUs)
                           : -1;
  if (n != unit->fullLength) {
    free(buf);
    return DR_NEED_IDR;
  }
  // From here on the asynchronous decoder queue owns the assembled bytes.
  return sink(buf, n, hevc, tenBit, fullChroma, unit->hdrActive,
              unit->frameNumber, unit->frameHostProcessingLatency, assemblyUs)
             ? DR_OK : DR_NEED_IDR;
}
int mdStart(const char *version, const char *gfe, const char *url, int modes,
            int w, int h, int fps, int rate, int profile, const uint8_t *key,
            const uint8_t *iv, MDFrame frame, MDRumble rumbleSink, void (^onEnd)(int)) {
  SERVER_INFORMATION host;
  STREAM_CONFIGURATION config;
  DECODER_RENDERER_CALLBACKS video;
  CONNECTION_LISTENER_CALLBACKS events;
  LiInitializeServerInformation(&host);
  LiInitializeStreamConfiguration(&config);
  LiInitializeVideoCallbacks(&video);
  LiInitializeConnectionCallbacks(&events);
  host.address = "127.0.0.1";
  host.serverInfoAppVersion = version;
  host.serverInfoGfeVersion = gfe;
  host.rtspSessionUrl = url;
  host.serverCodecModeSupport = modes;
  config.width = w;
  config.height = h;
  config.fps = fps;
  config.bitrate = rate;
  config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
  config.supportedVideoFormats = profile == 1 ? VIDEO_FORMAT_H265_MAIN10
                                 : profile == 2
                                     ? VIDEO_FORMAT_H264_HIGH8_444
                                     : (VIDEO_FORMAT_H264 | VIDEO_FORMAT_H265);
  config.streamingRemotely = STREAM_CFG_LOCAL;
  config.packetSize = 1392;
  config.colorSpace = COLORSPACE_REC_709;
  config.encryptionFlags = ENCFLG_ALL;
  memcpy(config.remoteInputAesKey, key, 16);
  memcpy(config.remoteInputAesIv, iv, 16);
  video.setup = setup;
  video.submitDecodeUnit = submit;
  events.rumble = rumble;
  motors = Block_copy(rumbleSink);
  events.connectionTerminated = ended;
  sink = Block_copy(frame);
  failure = Block_copy(onEnd);
  return LiStartConnection(&host, &config, &events, &video, NULL, NULL, 0, NULL,
                           0);
}
void mdStop(int started, int relayClosed) {
  if (started) {
    if (relayClosed)
      LiStopConnectionAfterRelayClosed();
    else
      LiStopConnection();
  }
  Block_release(motors);
  motors = NULL;
  Block_release(sink);
  Block_release(failure);
  sink = NULL;
  failure = NULL;
}
void mdInterrupt(void) { LiInterruptConnection(); }
void mdPad(short number, short active, int buttons, uint8_t lt, uint8_t rt, int16_t lx, int16_t ly,
           int16_t rx, int16_t ry) {
  LiSendMultiControllerEvent(number, active, buttons, lt, rt, lx, ly, rx, ry);
}
int mdTouchSupported(void) {
  return (LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS) != 0;
}
void mdTouch(uint8_t kind, uint32_t id, float x, float y, float pressure) {
  LiSendTouchEvent(kind, id, x, y, pressure, 0, 0, LI_ROT_UNKNOWN);
}
