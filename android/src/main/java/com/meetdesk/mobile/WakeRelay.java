package com.meetdesk.mobile;

import android.os.Handler;
import android.os.Looper;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.Message;
import hbb.MessageOuterClass.Misc;
import hbb.MessageOuterClass.PeerInfo;

import java.io.IOException;
import java.util.function.Consumer;

final class WakeRelay implements DesktopSession.Tool, DesktopSession.Listener {
    private final Handler main = new Handler(Looper.getMainLooper());
    private final DesktopSession session;
    private final byte[] mac;
    private final Consumer<String> finished;
    private volatile String result;
    private final Runnable timeout = () -> finish("未收到代发设备确认，请检查其在线状态");

    WakeRelay(Account account, String senderId, byte[] mac, Consumer<String> finished) {
        this.mac = mac;
        this.finished = finished;
        session = new DesktopSession(account, senderId, "control", this, this);
    }

    void start() {
        main.postDelayed(timeout, 25000);
        session.start(null);
    }

    void cancel() {
        main.removeCallbacks(timeout);
        session.close();
    }

    private synchronized void finish(String message) {
        if (result != null) return;
        result = message;
        cancel();
    }

    public void connected(Wire wire, PeerInfo peer) throws IOException {
        if (!peer.getMeetdeskWakeSupported()) throw new IOException("该设备未提供代发唤醒包功能，请更新 MeetDesk");
        wire.send(Message.newBuilder().setMisc(Misc.newBuilder()
                .setMeetdeskWakeMac(ByteString.copyFrom(mac))).build());
    }

    public void handle(Message message) {
        if (message.hasMisc() && message.getMisc().hasMeetdeskWakeSent())
            finish(message.getMisc().getMeetdeskWakeSent()
                    ? "代发设备已发送唤醒包，等待目标上线" : "代发设备未能发送唤醒包");
    }

    public void display(int width, int height) {}
    public void status(String text) {}
    public void close() { main.removeCallbacks(timeout); }

    public void ended(String reason) {
        main.post(() -> finished.accept(result == null ? reason : result));
    }
}
