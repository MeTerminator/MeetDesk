package com.meetdesk.mobile;

import hbb.Rendezvous.IdPk;

import java.io.Closeable;
import java.util.List;
import java.util.concurrent.*;
import javax.net.ssl.SSLSocketFactory;

/** Overlap slow LAN identity reads, but exchange keys on only one socket at a time. */
final class LanDial implements Closeable {
    private final Wire[] candidates;
    private volatile boolean closed;

    LanDial(int count, SSLSocketFactory tls) {
        candidates = new Wire[Math.min(count, 4)];
        for (int i = 0; i < candidates.length; i++) candidates[i] = new Wire(tls);
    }

    private static final class Verified {
        final Wire wire;
        final IdPk peer;

        Verified(Wire wire, IdPk peer) {
            this.wire = wire;
            this.peer = peer;
        }
    }

    Wire connect(List<String> addresses, String target, byte[] key) throws InterruptedException {
        ExecutorService pool = Executors.newCachedThreadPool();
        CompletionService<Verified> results = new ExecutorCompletionService<>(pool);
        Wire winner = null;
        try {
            int next = 0, pending = 0;
            long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
            while (!closed && deadline - System.nanoTime() > 0) {
                if (next < candidates.length) {
                    Wire wire = candidates[next];
                    String endpoint = addresses.get(next++);
                    results.submit(() -> {
                        try {
                            wire.connect(endpoint, 0, 750);
                            return new Verified(wire, wire.readIdentity(target, key));
                        } catch (Exception failure) {
                            wire.close();
                            return null;
                        }
                    });
                    pending++;
                }
                if (pending == 0) break;
                long remaining = deadline - System.nanoTime();
                if (remaining <= 0) break;
                long wait = next < candidates.length
                        ? Math.min(remaining, TimeUnit.MILLISECONDS.toNanos(120)) : remaining;
                Future<Verified> result = results.poll(wait, TimeUnit.NANOSECONDS);
                if (result == null) continue;
                pending--;
                try {
                    Verified verified = result.get();
                    if (verified == null || closed) continue;
                    try {
                        verified.wire.exchange(verified.peer);
                        winner = verified.wire;
                        return winner;
                    } catch (Exception failure) {
                        verified.wire.close();
                    }
                } catch (ExecutionException failure) {
                    // Another interface may still reach the host.
                }
            }
            return null;
        } finally {
            for (Wire wire : candidates) if (wire != winner) wire.close();
            pool.shutdownNow();
        }
    }

    @Override public void close() {
        closed = true;
        for (Wire wire : candidates) wire.close();
    }
}
