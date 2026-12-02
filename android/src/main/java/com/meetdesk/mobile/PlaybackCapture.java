package com.meetdesk.mobile;

import android.annotation.SuppressLint;
import android.annotation.TargetApi;
import android.media.*;
import android.media.projection.MediaProjection;
import android.os.Process;

import java.nio.ByteBuffer;
import java.util.function.Consumer;

final class PlaybackCapture {
    private static final int RATE = 48000;

    @SuppressLint("MissingPermission")
    @TargetApi(29)
    static void run(MediaProjection projection, HostTransport host, Consumer<String> error) {
        try {
            AudioPlaybackCaptureConfiguration config =
                    new AudioPlaybackCaptureConfiguration.Builder(projection)
                            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                            .addMatchingUsage(AudioAttributes.USAGE_GAME)
                            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                            .excludeUid(Process.myUid())
                            .build();
            encode(
                    new AudioRecord.Builder().setAudioPlaybackCaptureConfig(config),
                    2,
                    host::audio,
                    reason -> error.accept("共享声音已停止 · " + reason));
        } catch (RuntimeException errorCreatingCapture) {
            error.accept("共享声音已停止 · " + errorCreatingCapture.getMessage());
        }
    }

    @SuppressLint("MissingPermission")
    static void microphone(Consumer<byte[]> frame, Consumer<String> error) {
        encode(
                new AudioRecord.Builder()
                        .setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION),
                1,
                frame,
                error);
    }

    @SuppressLint("MissingPermission")
    private static void encode(
            AudioRecord.Builder builder,
            int channels,
            Consumer<byte[]> frame,
            Consumer<String> error) {
        AudioRecord record = null;
        MediaCodec encoder = null;
        int mask = channels == 1 ? AudioFormat.CHANNEL_IN_MONO : AudioFormat.CHANNEL_IN_STEREO;
        int block = 960 * channels * 2;
        try {
            AudioFormat format =
                    new AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(RATE)
                            .setChannelMask(mask)
                            .build();
            record =
                    builder.setAudioFormat(format)
                            .setBufferSizeInBytes(
                                    Math.max(
                                            block * 4,
                                            AudioRecord.getMinBufferSize(
                                                    RATE, mask, AudioFormat.ENCODING_PCM_16BIT)))
                            .build();
            MediaFormat opus =
                    MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, channels);
            opus.setInteger(MediaFormat.KEY_BIT_RATE, 96000);
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS);
            encoder.configure(opus, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            encoder.start();
            record.startRecording();
            if (record.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING)
                throw new IllegalStateException("无法启动音频采集");
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            long samples = 0;
            byte[] pcm = new byte[block];
            while (!Thread.currentThread().isInterrupted()) {
                int idx = encoder.dequeueInputBuffer(10000);
                if (idx >= 0) {
                    int filled = 0;
                    while (filled < block) {
                        int n = record.read(pcm, filled, block - filled, AudioRecord.READ_BLOCKING);
                        if (n <= 0) throw new IllegalStateException("音频采集已停止");
                        filled += n;
                    }
                    ByteBuffer in = encoder.getInputBuffer(idx);
                    in.clear();
                    in.put(pcm);
                    encoder.queueInputBuffer(idx, 0, block, samples * 1000000 / RATE, 0);
                    samples += 960;
                }
                for (int out; (out = encoder.dequeueOutputBuffer(info, 0)) >= 0; ) {
                    try {
                        if (info.size > 0
                                && (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                            ByteBuffer b = encoder.getOutputBuffer(out);
                            b.position(info.offset);
                            byte[] payload = new byte[info.size];
                            b.get(payload);
                            frame.accept(payload);
                        }
                    } finally {
                        encoder.releaseOutputBuffer(out, false);
                    }
                }
            }
        } catch (Exception e) {
            if (!Thread.currentThread().isInterrupted()) error.accept(e.getMessage());
        } finally {
            if (record != null) record.release();
            if (encoder != null) encoder.release();
        }
    }
}
