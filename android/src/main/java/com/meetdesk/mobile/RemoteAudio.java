package com.meetdesk.mobile;

import android.media.*;

import com.google.protobuf.ByteString;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.concurrent.ArrayBlockingQueue;

/** Plays the Opus packets in a desktop session without blocking video or input. */
final class RemoteAudio implements AutoCloseable {
    // PulseAudio may deliver several hundred milliseconds of 10 ms packets in one burst.
    private final ArrayBlockingQueue<Packet> packets = new ArrayBlockingQueue<>(48);

    private static final class Packet {
        final int rate, channels;
        final ByteString data;

        Packet(int rate, int channels, ByteString data) {
            this.rate = rate;
            this.channels = channels;
            this.data = data;
        }
    }

    private int rate, channels;
    private Thread worker;
    private volatile boolean closed;
    private MediaCodec decoder;
    private AudioTrack track;

    void format(int rate, int channels) {
        this.rate = rate;
        this.channels =
                (channels == 1 || channels == 2)
                                && (rate == 8000
                                        || rate == 12000
                                        || rate == 16000
                                        || rate == 24000
                                        || rate == 48000)
                        ? channels
                        : 0;
    }

    void frame(ByteString data) {
        if (closed || channels == 0 || data.isEmpty() || data.size() > 8192) return;
        if (worker == null) {
            worker = new Thread(this::play, "meetdesk-audio-out");
            worker.start();
        }
        Packet packet = new Packet(rate, channels, data);
        if (!packets.offer(packet)) {
            packets.poll();
            packets.offer(packet);
        }
    }

    private void play() {
        int activeRate = 0, activeChannels = 0;
        try {
            while (!closed) {
                Packet packet = packets.take();
                if (packet.rate != activeRate || packet.channels != activeChannels) {
                    release();
                    activeRate = packet.rate;
                    activeChannels = packet.channels;
                    MediaFormat f =
                            MediaFormat.createAudioFormat(
                                    MediaFormat.MIMETYPE_AUDIO_OPUS, 48000, activeChannels);
                    ByteBuffer header = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN);
                    header.put(
                            new byte[] {
                                'O', 'p', 'u', 's', 'H', 'e', 'a', 'd', 1, (byte) activeChannels
                            });
                    header.putShort((short) 0)
                            .putInt(activeRate)
                            .putShort((short) 0)
                            .put((byte) 0)
                            .flip();
                    f.setByteBuffer("csd-0", header);
                    f.setByteBuffer("csd-1", ByteBuffer.allocate(8));
                    f.setByteBuffer("csd-2", ByteBuffer.allocate(8));
                    decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS);
                    decoder.configure(f, null, null, 0);
                    decoder.start();
                }
                int index = decoder.dequeueInputBuffer(10000);
                if (index >= 0) {
                    ByteBuffer in = decoder.getInputBuffer(index);
                    in.clear();
                    in.put(packet.data.asReadOnlyByteBuffer());
                    decoder.queueInputBuffer(
                            index, 0, packet.data.size(), System.nanoTime() / 1000, 0);
                }
                MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                while (!closed) {
                    int out = decoder.dequeueOutputBuffer(info, 3000);
                    if (out == MediaCodec.INFO_TRY_AGAIN_LATER) break;
                    if (out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        if (track != null) track.release();
                        MediaFormat pcm = decoder.getOutputFormat();
                        int mask =
                                pcm.getInteger(MediaFormat.KEY_CHANNEL_COUNT) == 1
                                        ? AudioFormat.CHANNEL_OUT_MONO
                                        : AudioFormat.CHANNEL_OUT_STEREO;
                        int hz = pcm.getInteger(MediaFormat.KEY_SAMPLE_RATE);
                        track =
                                new AudioTrack.Builder()
                                        .setAudioAttributes(
                                                new AudioAttributes.Builder()
                                                        .setUsage(AudioAttributes.USAGE_MEDIA)
                                                        .build())
                                        .setAudioFormat(
                                                new AudioFormat.Builder()
                                                        .setSampleRate(hz)
                                                        .setChannelMask(mask)
                                                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                                        .build())
                                        .setBufferSizeInBytes(
                                                Math.max(
                                                        3840,
                                                        AudioTrack.getMinBufferSize(
                                                                hz,
                                                                mask,
                                                                AudioFormat.ENCODING_PCM_16BIT)))
                                        .build();
                        track.play();
                    } else if (out >= 0) {
                        try {
                            if (track != null && info.size > 0) {
                                ByteBuffer pcm = decoder.getOutputBuffer(out);
                                pcm.position(info.offset);
                                pcm.limit(info.offset + info.size);
                                while (!closed
                                        && pcm.hasRemaining()
                                        && track.write(
                                                        pcm,
                                                        pcm.remaining(),
                                                        AudioTrack.WRITE_BLOCKING)
                                                > 0) {}
                            }
                        } finally {
                            decoder.releaseOutputBuffer(out, false);
                        }
                    }
                }
            }
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        } catch (Exception e) {
            android.util.Log.w("MeetDesk", "Remote audio playback stopped", e);
        } finally {
            release();
        }
    }

    private void release() {
        if (track != null) {
            track.release();
            track = null;
        }
        if (decoder != null) {
            decoder.release();
            decoder = null;
        }
    }

    public void close() {
        closed = true;
        packets.clear();
        if (worker != null) worker.interrupt();
    }
}
