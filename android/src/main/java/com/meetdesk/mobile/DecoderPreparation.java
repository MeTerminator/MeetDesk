package com.meetdesk.mobile;

import android.media.MediaCodec;
import java.io.IOException;
import java.util.concurrent.CompletableFuture;
import java.util.function.Consumer;

/** One allocation per stream. Either the matching keyframe or cleanup owns the result. */
final class DecoderPreparation<T> implements AutoCloseable {
    private final String mime;
    private final Consumer<T> release;
    private CompletableFuture<T> pending;

    DecoderPreparation(String mime, CompletableFuture<T> pending, Consumer<T> release) {
        this.mime = mime;
        this.pending = pending;
        this.release = release;
    }

    static DecoderPreparation<MediaCodec> allocateDecoder(String mime) {
        return new DecoderPreparation<>(mime, CompletableFuture.supplyAsync(() -> {
            try {
                return MediaCodec.createDecoderByType(mime);
            } catch (IOException | RuntimeException unavailable) {
                // A limited device may need to release the previous decoder first.
                return null;
            }
        }), MediaCodec::release);
    }

    T take(String requested) {
        CompletableFuture<T> result;
        synchronized (this) {
            if (pending == null) return null;
            if (!mime.equals(requested)) {
                close();
                return null;
            }
            result = pending;
            pending = null;
        }
        return result.join();
    }

    @Override public synchronized void close() {
        if (pending == null) return;
        // Cancellation would lose the codec if allocation is already running.
        // Release off the UI thread even when the result is already available.
        pending.thenAcceptAsync(codec -> {
            if (codec != null) release.accept(codec);
        });
        pending = null;
    }
}
