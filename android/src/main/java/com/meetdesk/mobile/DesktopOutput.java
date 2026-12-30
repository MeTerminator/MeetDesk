package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.app.Dialog;
import android.app.Presentation;
import android.graphics.Color;
import android.hardware.display.DisplayManager;
import android.view.*;
import android.widget.*;

import java.util.ArrayList;

/** One decoder, with the phone surface kept alive for immediate fallback. */
final class DesktopOutput {
    private final MainActivity ui;
    private final DesktopSession session;
    private final DesktopPointer pointer;
    private final DesktopViewport phone;
    private final int[] extent;
    private Presentation presentation;
    private SurfaceView video;
    private Dialog controls;
    private ScreenKeyboard keyboard;
    private boolean routed;

    DesktopOutput(MainActivity ui, DesktopSession session, DesktopPointer pointer,
            DesktopViewport phone, int[] extent) {
        this.ui = ui;
        this.session = session;
        this.pointer = pointer;
        this.phone = phone;
        this.extent = extent;
    }

    Display display() {
        return presentation == null ? phone.getDisplay() : presentation.getDisplay();
    }

    void choose() {
        ArrayList<Display> screens = new ArrayList<>();
        DisplayManager manager = ui.getSystemService(DisplayManager.class);
        for (Display screen : manager.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION)) {
            if (screen.isValid() && !screen.equals(phone.getDisplay())) screens.add(screen);
        }
        if (screens.isEmpty()) {
            ui.trackDesktopDialog(new AlertDialog.Builder(ui).setTitle("未检测到独立外屏")
                    .setMessage("请先连接支持独立显示的无线投屏或有线外屏。仅支持镜像的设备无法分开显示画面和控制区。")
                    .setPositiveButton("知道了", null).show());
            return;
        }
        String[] items = new String[screens.size() * 2];
        for (int i = 0; i < screens.size(); i++) {
            String name = screens.get(i).getName() + " · ";
            items[2 * i] = name + "全屏触控板";
            items[2 * i + 1] = name + "全屏键盘";
        }
        ui.trackDesktopDialog(new AlertDialog.Builder(ui).setTitle("外屏显示远控画面")
                .setItems(items, (d, i) -> start(screens.get(i / 2), i % 2 != 0))
                .setNegativeButton("取消", null).show());
    }

    private void start(Display screen, boolean keys) {
        if (presentation != null || !phone.isShown() || !session.hostInputEnabled) return;
        if (!screen.isValid()) {
            Toast.makeText(ui, "外屏已断开", Toast.LENGTH_SHORT).show();
            return;
        }
        Presentation output = new Presentation(ui, screen);
        presentation = output;
        FrameLayout root = new FrameLayout(output.getContext());
        root.setBackgroundColor(Color.BLACK);
        video = new SurfaceView(output.getContext());
        root.addView(video, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        root.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            if (output == presentation && (r - l != or - ol || b - t != ob - ot)) fit();
        });
        video.getHolder().addCallback(new SurfaceHolder.Callback() {
            public void surfaceCreated(SurfaceHolder holder) {
                if (output != presentation) return;
                if (!session.hostInputEnabled || !session.routeVideo(holder.getSurface())) {
                    stop();
                    Toast.makeText(ui, "远控画面暂不可用", Toast.LENGTH_SHORT).show();
                    return;
                }
                routed = true;
                session.setHdrDisplay(screen);
                moveCursor(root, video);
                pointer.suspendInput();
                showControls();
                if (keys) showKeyboard();
            }

            public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {}

            public void surfaceDestroyed(SurfaceHolder holder) {
                // A display removal may already be inside Dialog.dismiss().
                if (output == presentation) stop(true);
            }
        });
        output.setContentView(root);
        output.setOnDismissListener(d -> {
            if (presentation == output) stop();
        });
        try {
            output.show();
            ui.trackDesktopDialog(output);
        } catch (WindowManager.InvalidDisplayException | WindowManager.BadTokenException e) {
            stop();
            Toast.makeText(ui, "外屏已断开或不可用", Toast.LENGTH_SHORT).show();
        }
    }

    static float fitScale(int width, int height, int availableWidth, int availableHeight) {
        return Math.min((float) availableWidth / width, (float) availableHeight / height);
    }

    void fit() {
        if (video == null || extent[0] <= 0 || extent[1] <= 0) return;
        View root = (View) video.getParent();
        float ratio = fitScale(extent[0], extent[1], root.getWidth(), root.getHeight());
        if (ratio <= 0) return;
        video.setLayoutParams(new FrameLayout.LayoutParams(Math.max(1, Math.round(extent[0] * ratio)),
                Math.max(1, Math.round(extent[1] * ratio)), Gravity.CENTER));
    }

    private void moveCursor(FrameLayout parent, SurfaceView target) {
        DesktopCursor cursor = session.cursor;
        ((ViewGroup) cursor.getParent()).removeView(cursor);
        cursor.video = target;
        parent.addView(cursor, new FrameLayout.LayoutParams(-1, -1));
    }

    private void showControls() {
        Dialog pad = new Dialog(ui, android.R.style.Theme_Material_NoActionBar_Fullscreen);
        controls = pad;
        LinearLayout panel = new LinearLayout(ui);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setBackgroundColor(0xff101925);
        LinearLayout bar = new LinearLayout(ui);
        panel.addView(bar);
        bar.addView(ui.button("切换到键盘", this::showKeyboard), new LinearLayout.LayoutParams(0, -2, 1));
        bar.addView(ui.button("退出外屏", this::stop), new LinearLayout.LayoutParams(0, -2, 1));
        TextView area = new TextView(ui);
        area.setBackgroundColor(0xff182333);
        area.setGravity(Gravity.CENTER);
        area.setTextColor(0xffc9d2de);
        area.setText("单指移动指针 · 轻点左击 · 长按右击\n双指滑动滚动页面");
        area.setOnTouchListener(pointer::trackpadTouch);
        panel.addView(area, new LinearLayout.LayoutParams(-1, 0, 1));
        pad.setContentView(panel);
        pad.setOnDismissListener(d -> {
            if (controls == pad) stop();
        });
        pad.show();
        ui.trackDesktopDialog(pad);
    }

    private void showKeyboard() {
        pointer.suspendInput();
        keyboard = new ScreenKeyboard(ui, session, phone, true);
    }

    void stop() {
        stop(false);
    }

    private void stop(boolean destroyingSurface) {
        Presentation output = presentation;
        if (output == null) return;
        presentation = null;
        if (routed) {
            routed = false;
            pointer.suspendInput();
            session.routeVideo(phone.video.getHolder().getSurface());
            session.setHdrDisplay(phone.getDisplay());
            moveCursor(phone.picture, phone.video);
        }
        video = null;
        if (keyboard != null) keyboard.dismiss();
        keyboard = null;
        if (controls != null) controls.dismiss();
        controls = null;
        if (destroyingSurface) new android.os.Handler(ui.getMainLooper()).post(output::dismiss);
        else output.dismiss();
    }
}
