package com.meetdesk.mobile;

import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.PointF;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;

import java.util.HashMap;
import java.util.Map;

/** Positions are relative to the distance a key can travel inside the session canvas. */
final class ScreenKeyLayout extends FrameLayout {
    private final SharedPreferences prefs;
    private final Map<View, Integer> slots = new HashMap<>();
    private final Map<View, PointF> draft = new HashMap<>();
    private final Map<View, PointF> grabs = new HashMap<>();
    private LinearLayout controls;
    private boolean landscape;
    private boolean reset;

    ScreenKeyLayout(Context context, SharedPreferences prefs) {
        super(context);
        this.prefs = prefs;
    }

    void addKey(int slot, View key, LayoutParams layout) {
        slots.put(key, slot);
        addView(key, layout);
    }

    private String prefix(View key) {
        return "overlay." + (landscape ? "landscape." : "portrait.") + slots.get(key) + ".";
    }

    @Override protected void onLayout(boolean changed, int left, int top, int right, int bottom) {
        super.onLayout(changed, left, top, right, bottom);
        boolean wide = getWidth() > getHeight();
        if (wide != landscape) {
            if (controls != null && (reset || !draft.isEmpty()))
                android.widget.Toast.makeText(getContext(), "已切换布局，未保存的位置已撤销",
                        android.widget.Toast.LENGTH_SHORT).show();
            draft.clear();
            grabs.clear();
            reset = false;
        }
        landscape = wide;
        for (View key : slots.keySet()) position(key);
    }

    private void position(View key) {
        PointF point = draft.get(key);
        String prefix = prefix(key);
        if (point == null && !reset && prefs.contains(prefix + "x") && prefs.contains(prefix + "y"))
            point = new PointF(prefs.getFloat(prefix + "x", 0), prefs.getFloat(prefix + "y", 0));
        key.setTranslationX(point == null ? 0 : point.x * (getWidth() - key.getWidth()) - key.getLeft());
        key.setTranslationY(point == null ? 0 : point.y * (getHeight() - key.getHeight()) - key.getTop());
    }

    void beginEdit() {
        if (controls != null) return;
        setClickable(true);
        controls = new LinearLayout(getContext());
        addView(controls, new LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.CENTER_HORIZONTAL));
        command("重置", () -> {
            draft.clear();
            reset = true;
            requestLayout();
        });
        command("取消", () -> finish(false));
        command("保存", () -> finish(true));
    }

    private void command(String label, Runnable action) {
        Button button = new Button(getContext());
        button.setText(label);
        controls.addView(button);
        button.setOnClickListener(v -> action.run());
    }

    private void finish(boolean save) {
        if (save) {
            SharedPreferences.Editor editor = prefs.edit();
            for (View key : slots.keySet()) {
                String prefix = prefix(key);
                PointF point = draft.get(key);
                if (point != null) {
                    editor.putFloat(prefix + "x", point.x).putFloat(prefix + "y", point.y);
                } else if (reset) {
                    editor.remove(prefix + "x").remove(prefix + "y");
                }
            }
            editor.apply();
        }
        removeView(controls);
        controls = null;
        setClickable(false);
        draft.clear();
        grabs.clear();
        reset = false;
        requestLayout();
    }

    boolean drag(View key, MotionEvent event) {
        if (controls == null) return false;
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                grabs.put(key, new PointF(event.getX(), event.getY()));
                break;
            case MotionEvent.ACTION_MOVE:
            case MotionEvent.ACTION_UP:
                PointF grab = grabs.get(key);
                if (grab != null) {
                    float x = key.getX() + event.getX() - grab.x;
                    float y = key.getY() + event.getY() - grab.y;
                    draft.put(key, new PointF(fraction(x, getWidth() - key.getWidth()),
                            fraction(y, getHeight() - key.getHeight())));
                    position(key);
                }
                if (event.getActionMasked() == MotionEvent.ACTION_UP) grabs.remove(key);
                break;
            case MotionEvent.ACTION_CANCEL:
                grabs.remove(key);
                break;
        }
        return true;
    }

    private static float fraction(float position, int travel) {
        return travel <= 0 ? 0 : Math.max(0, Math.min(1, position / travel));
    }
}
