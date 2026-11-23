#include "meetdesk_stream.h"

#ifdef HAVE_FFMPEG
#include "backend/nvhttp.h"

#include <Limelight.h>
#include <QCoreApplication>
#include <QtEndian>
#include <openssl/rand.h>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
}

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <vector>

#ifdef Q_OS_WIN
#include <fcntl.h>
#include <io.h>
#endif

namespace {
using Clock = std::chrono::steady_clock;

// The Qt session displays sRGB. Convert HDR10 PQ to linear BT.2020 before
// gamut conversion and roll highlights off above the desktop's midtones.
void toneMapHdr(const std::vector<uint16_t>& input, std::vector<uint8_t>& output)
{
    static const auto pq = [] {
        std::array<float, 4096> table {};
        for (size_t i = 0; i < table.size(); ++i) {
            const float v = std::pow(float(i) / float(table.size() - 1), 32.0f / 2523.0f);
            table[i] = (10000.0f / 203.0f) *
                       std::pow(std::max(v - 3424.0f / 4096.0f, 0.0f) /
                                (2413.0f / 128.0f - (2392.0f / 128.0f) * v),
                                16384.0f / 2610.0f);
        }
        return table;
    }();
    static const auto srgb = [] {
        std::array<uint8_t, 4096> table {};
        for (size_t i = 0; i < table.size(); ++i) {
            const float v = float(i) / float(table.size() - 1);
            const float encoded = v <= 0.0031308f ? 12.92f * v : 1.055f * std::pow(v, 1.0f / 2.4f) - 0.055f;
            table[i] = static_cast<uint8_t>(encoded * 255.0f + 0.5f);
        }
        return table;
    }();
    const auto encode = [](float value) {
        return srgb[static_cast<size_t>(std::clamp(value, 0.0f, 1.0f) * 4095.0f + 0.5f)];
    };
    for (size_t i = 0; i < output.size(); i += 4) {
        const float r = pq[input[i] >> 4], g = pq[input[i + 1] >> 4], b = pq[input[i + 2] >> 4];
        const float red = 1.6605f * r - 0.5876f * g - 0.0728f * b;
        const float green = -0.1246f * r + 1.1329f * g - 0.0083f * b;
        const float blue = -0.0182f * r - 0.1006f * g + 1.1187f * b;
        const float peak = std::max({red, green, blue});
        const float excess = peak - 0.75f;
        const float scale = excess > 0.0f ? (0.75f + 0.25f * excess / (excess + 0.10f)) / peak : 1.0f;
        output[i] = encode(blue * scale);
        output[i + 1] = encode(green * scale);
        output[i + 2] = encode(red * scale);
        output[i + 3] = 255;
    }
}

// Moonlight-common-c uses one active connection per process.
class FrameOutput {
public:
    ~FrameOutput()
    {
        sws_freeContext(converter);
        av_frame_free(&frame);
        av_packet_free(&packet);
        avcodec_free_context(&decoder);
    }

    int open(int format)
    {
        const AVCodecID id = (format & VIDEO_FORMAT_MASK_H265) ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264;
        const AVCodec* codec = avcodec_find_decoder(id);
        if (!codec) {
            return -1;
        }
        decoder = avcodec_alloc_context3(codec);
        if (!decoder || !frame || !packet) {
            return -1;
        }
        decoder->thread_count = 2;
        decoder->thread_type = FF_THREAD_SLICE;
        decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
        return avcodec_open2(decoder, codec, nullptr);
    }

    int submit(const DECODE_UNIT& unit)
    {
        if (unit.fullLength <= 0 || unit.fullLength > 8 * 1024 * 1024) {
            return DR_NEED_IDR;
        }
        av_packet_unref(packet);
        if (av_new_packet(packet, unit.fullLength) < 0) {
            return DR_NEED_IDR;
        }
        int offset = 0;
        for (auto entry = unit.bufferList; entry; entry = entry->next) {
            if (entry->length <= 0 || entry->length > unit.fullLength - offset) {
                return DR_NEED_IDR;
            }
            std::memcpy(packet->data + offset, entry->data, entry->length);
            offset += entry->length;
        }
        const auto begin = Clock::now();
        if (offset != unit.fullLength || avcodec_send_packet(decoder, packet) < 0) {
            return DR_NEED_IDR;
        }
        bytes += unit.fullLength;
        if (lastFrame > 0 && unit.frameNumber > lastFrame) {
            lost += unit.frameNumber - lastFrame - 1;
        }
        lastFrame = unit.frameNumber;
        assemblyTime += (unit.enqueueTimeUs - std::min(unit.enqueueTimeUs, unit.receiveTimeUs)) / 1000.0;
        ++assembled;
        if (unit.frameHostProcessingLatency) {
            hostTime += unit.frameHostProcessingLatency / 10.0;
            ++hostSamples;
        }

        int result;
        while ((result = avcodec_receive_frame(decoder, frame)) == 0) {
            decodeTime += std::chrono::duration<double, std::milli>(Clock::now() - begin).count();
            if (!writeFrame(unit)) {
                finish();
                return DR_OK;
            }
            av_frame_unref(frame);
            ++frames;
        }

        const auto now = Clock::now();
        const double seconds = std::chrono::duration<double>(now - sampleStarted).count();
        if (seconds >= 1.0 && frames > 0) {
            uint32_t rtt = 0, variance = 0;
            LiGetEstimatedRttInfo(&rtt, &variance);
            if (std::fprintf(stdout, "MEETDESK_MOONLIGHT_STATS %.1f %.2f %u %.2f %.1f %.1f %.1f %d\n",
                             frames / seconds, bytes * 8.0 / seconds / 1000000, rtt,
                             lost * 100.0 / (assembled + lost), decodeTime / frames,
                             assemblyTime / assembled, hostSamples ? hostTime / hostSamples : -1.0,
                             decoder->codec_id == AV_CODEC_ID_HEVC ? 265 : 264) < 0 ||
                std::fflush(stdout) != 0) {
                finish();
            }
            sampleStarted = now;
            bytes = 0;
            frames = 0;
            lost = 0;
            decodeTime = 0;
            assemblyTime = 0;
            hostTime = 0;
            assembled = 0;
            hostSamples = 0;
        }
        return result == AVERROR(EAGAIN) ? DR_OK : DR_NEED_IDR;
    }

    void finish()
    {
        const std::lock_guard<std::mutex> lock(mutex);
        finished = true;
        done.notify_one();
    }

    void wait()
    {
        std::unique_lock<std::mutex> lock(mutex);
        done.wait(lock, [this] { return finished; });
    }

private:
    bool writeFrame(const DECODE_UNIT& unit)
    {
        const int w = frame->width;
        const int h = frame->height;
        if (w <= 0 || h <= 0 || w > 4096 || h > 4096 || w * h > 3840 * 2160) {
            return false;
        }
        const auto format = static_cast<AVPixelFormat>(frame->format);
        const auto* descriptor = av_pix_fmt_desc_get(format);
        const bool hdr = frame->color_trc == AVCOL_TRC_SMPTE2084 ||
                         (frame->color_trc == AVCOL_TRC_UNSPECIFIED && unit.hdrActive &&
                          descriptor && descriptor->comp[0].depth >= 10);
        converter = sws_getCachedContext(converter, w, h, format,
                                         w, h, hdr ? AV_PIX_FMT_RGBA64 : AV_PIX_FMT_BGRA,
                                         SWS_BILINEAR, nullptr, nullptr, nullptr);
        if (!converter) {
            return false;
        }
        const int* coefficients = sws_getCoefficients(hdr || frame->colorspace == AVCOL_SPC_BT2020_NCL
                                                       ? SWS_CS_BT2020
                                                       : frame->colorspace == AVCOL_SPC_SMPTE170M
                                                         ? SWS_CS_ITU601 : SWS_CS_ITU709);
        sws_setColorspaceDetails(converter, coefficients, frame->color_range == AVCOL_RANGE_JPEG,
                                 coefficients, 1, 0, 1 << 16, 1 << 16);
        const int stride = w * 4;
        pixels.resize(static_cast<size_t>(stride) * h);
        if (hdr) {
            hdrPixels.resize(pixels.size());
        }
        uint8_t* planes[] = {hdr ? reinterpret_cast<uint8_t*>(hdrPixels.data()) : pixels.data()};
        const int strides[] = {hdr ? stride * 2 : stride};
        if (sws_scale(converter, frame->data, frame->linesize, 0, h, planes, strides) != h) {
            return false;
        }
        if (hdr) {
            toneMapHdr(hdrPixels, pixels);
        }

        const bool trueColor = descriptor && descriptor->nb_components >= 3 &&
                               descriptor->log2_chroma_w == 0 && descriptor->log2_chroma_h == 0;
        const int mode = int(hdr) | (int(trueColor) << 1);
        if (mode != lastMode) {
            if (std::fprintf(stdout, "MEETDESK_VIDEO_MODE %d\n", mode) < 0) {
                return false;
            }
            lastMode = mode;
        }
        return std::fprintf(stdout, "MEETDESK_FRAME %d %d\n", w, h) > 0 &&
               std::fwrite(pixels.data(), 1, pixels.size(), stdout) == pixels.size() &&
               std::fflush(stdout) == 0;
    }

    AVCodecContext* decoder = nullptr;
    AVPacket* packet = av_packet_alloc();
    AVFrame* frame = av_frame_alloc();
    SwsContext* converter = nullptr;
    std::vector<uint8_t> pixels;
    std::vector<uint16_t> hdrPixels;
    int lastMode = -1;
    Clock::time_point sampleStarted = Clock::now();
    uint64_t bytes = 0;
    int frames = 0;
    int lost = 0;
    int lastFrame = 0;
    double decodeTime = 0;
    double assemblyTime = 0;
    double hostTime = 0;
    int assembled = 0;
    int hostSamples = 0;
    std::mutex mutex;
    std::condition_variable done;
    bool finished = false;
};

FrameOutput* output;
}

int runMeetDeskStream(int argc, char* argv[])
{
    if (argc != 4) {
        return 1;
    }
#ifdef Q_OS_WIN
    if (_setmode(_fileno(stdout), _O_BINARY) == -1) {
        return 1;
    }
#endif
    QCoreApplication app(argc, argv);
    const auto address = qEnvironmentVariable("MEETDESK_MOONLIGHT_RELAY");
    const auto prefix = QStringLiteral("127.0.0.1:");
    bool validPort = false;
    const auto port = address.mid(prefix.size()).toUShort(&validPort);
    const QSslCertificate certificate(qgetenv("MEETDESK_MOONLIGHT_CERT"));
    const int width = QByteArray(argv[2]).toInt();
    const int height = QByteArray(argv[3]).toInt();
    if (!address.startsWith(prefix) || !validPort || port <= 5 || certificate.isNull() ||
        qEnvironmentVariableIsEmpty("MEETDESK_MOONLIGHT_SESSION") ||
        width < 2 || height < 2 || width > 4096 || height > 4096 || width * height > 3840 * 2160) {
        return 1;
    }

    try {
        NvHTTP http(NvAddress(QStringLiteral("127.0.0.1"), port), port - 5, certificate, false);
        const QString info = http.getServerInfo(NvHTTP::NVLL_ERROR, true);
        const auto apps = http.getAppList();
        int desktop = 0;
        for (const auto& entry : apps) {
            if (entry.name == "Desktop") {
                desktop = entry.id;
                break;
            }
        }
        const int running = NvHTTP::getCurrentGame(info);
        if (desktop == 0 || (running != 0 && running != desktop)) {
            return 1;
        }

        STREAM_CONFIGURATION config;
        LiInitializeStreamConfiguration(&config);
        config.width = width;
        config.height = height;
        bool customFps = false;
        bool customBitrate = false;
        const int fps = qEnvironmentVariableIntValue("MEETDESK_VIDEO_FPS", &customFps);
        const int bitrate = qEnvironmentVariableIntValue("MEETDESK_VIDEO_BITRATE_KBPS", &customBitrate);
        config.fps = customFps ? qBound(5, fps, 240) : 60;
        config.bitrate = customBitrate ? qBound(1000, bitrate, 500000) : qBound(4000, width * height / 160, 30000);
        config.packetSize = 1024;
        config.streamingRemotely = STREAM_CFG_LOCAL;
        config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
        const int codecs = NvHTTP::getXmlString(info, "ServerCodecModeSupport").toInt();
        const bool hdr = qEnvironmentVariableIntValue("MEETDESK_VIDEO_HDR") == 1 &&
                         avcodec_find_decoder(AV_CODEC_ID_HEVC);
        const bool trueColor = qEnvironmentVariableIntValue("MEETDESK_VIDEO_444") == 1;
        config.supportedVideoFormats = VIDEO_FORMAT_H264;
        if (hdr && trueColor && (codecs & SCM_HEVC_REXT10_444)) {
            config.supportedVideoFormats = VIDEO_FORMAT_H265_REXT10_444;
        } else if (hdr && (codecs & SCM_HEVC_MAIN10)) {
            config.supportedVideoFormats = VIDEO_FORMAT_H265_MAIN10;
        } else if (trueColor && (codecs & SCM_H264_HIGH8_444)) {
            config.supportedVideoFormats = VIDEO_FORMAT_H264_HIGH8_444;
        }
        config.colorSpace = COLORSPACE_REC_709;
        config.colorRange = COLOR_RANGE_LIMITED;
        config.encryptionFlags = ENCFLG_ALL;
        if (RAND_bytes(reinterpret_cast<unsigned char*>(config.remoteInputAesKey), sizeof(config.remoteInputAesKey)) != 1 ||
            RAND_bytes(reinterpret_cast<unsigned char*>(config.remoteInputAesIv), 4) != 1) {
            return 1;
        }
        QString rtsp;
        // The shared MeetDesk session handles keyboard, mouse and playback.
        http.startApp(running ? "resume" : "launch", false, desktop, &config, false, true, 0, false, rtsp);

        const auto version = NvHTTP::getXmlString(info, "appversion").toUtf8();
        const auto gfe = NvHTTP::getXmlString(info, "GfeVersion").toUtf8();
        const auto url = rtsp.toUtf8();
        SERVER_INFORMATION host {};
        host.address = "127.0.0.1";
        host.serverInfoAppVersion = version.constData();
        host.serverInfoGfeVersion = gfe.constData();
        host.rtspSessionUrl = url.constData();
        host.serverCodecModeSupport = codecs;

        FrameOutput frames;
        output = &frames;
        CONNECTION_LISTENER_CALLBACKS connection {};
        connection.connectionTerminated = [](int) { output->finish(); };
        DECODER_RENDERER_CALLBACKS video {};
        video.setup = [](int format, int, int, int, void*, int) { return output->open(format); };
        video.submitDecodeUnit = [](PDECODE_UNIT unit) { return output->submit(*unit); };
        if (LiStartConnection(&host, &config, &connection, &video, nullptr, nullptr, 0, nullptr, 0) != 0) {
            return 1;
        }
        frames.wait();
        LiStopConnection();
        return 0;
    }
    catch (const std::exception& error) {
        std::fprintf(stderr, "MeetDesk stream setup failed: %s\n", error.what());
        return 1;
    }
}
#else
int runMeetDeskStream(int, char*[])
{
    return 1;
}
#endif
