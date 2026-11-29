package com.meetdesk.mobile;

import android.app.Service;
import android.content.Intent;
import android.os.*;

import java.io.IOException;

public final class TerminalWorker extends Service {
    static {
        System.loadLibrary("meetdesk_pty");
    }

    private static native long spawn(int rows, int cols);

    private static native void size(int fd, int rows, int cols);

    private static native void reap(int pid);

    private ParcelFileDescriptor master;
    private int pid;
    private final IConsole.Stub console =
            new IConsole.Stub() {
                public synchronized ParcelFileDescriptor open(int rows, int cols) {
                    stop();
                    long result = spawn(bound(rows), bound(cols));
                    if (result < 0) return null;
                    pid = (int) (result >>> 32);
                    master = ParcelFileDescriptor.adoptFd((int) result);
                    try {
                        return master.dup();
                    } catch (IOException e) {
                        stop();
                        return null;
                    }
                }

                public synchronized void resize(int rows, int cols) {
                    if (master != null) size(master.getFd(), bound(rows), bound(cols));
                }

                public synchronized void interruptCommand() {
                    if (pid > 0)
                        try {
                            android.system.Os.kill(-pid, android.system.OsConstants.SIGINT);
                        } catch (android.system.ErrnoException ignored) {
                        }
                }

                public synchronized void stop() {
                    if (master != null) {
                        try {
                            master.close();
                        } catch (IOException ignored) {
                        }
                        master = null;
                        reap(pid);
                        pid = 0;
                    }
                }
            };

    private static int bound(int n) {
        return Math.max(1, Math.min(n, 500));
    }

    public IBinder onBind(Intent intent) {
        return console;
    }

    public void onDestroy() {
        try {
            console.stop();
        } catch (RemoteException ignored) {
        }
        super.onDestroy();
    }
}
