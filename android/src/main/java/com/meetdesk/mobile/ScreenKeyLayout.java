package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.PointF;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;

import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/** Positions are relative to the distance a key can travel inside the session canvas. */
final class ScreenKeyLayout extends FrameLayout {
    private final SharedPreferences prefs;
    private final String profilePrefix;
    private final Map<View, Integer> slots = new HashMap<>();
    private final Map<View, PointF> draft = new HashMap<>();
    private final Map<View, PointF> grabs = new HashMap<>();
    private final Map<View, Integer> defaultSizes = new HashMap<>();
    private final Map<View, Integer> draftSizes = new HashMap<>();
    private final Set<View> lockable = new HashSet<>();
    private final Map<View, Boolean> draftLocks = new HashMap<>();
    private final Runnable releaseKeys;
    private final Set<View> moved = new HashSet<>();
    private static final int[] SIZES = {75, 100, 125, 150, 200};
    private AlertDialog sizeDialog;
    private LinearLayout controls;
    private boolean landscape;
    private boolean reset;

    ScreenKeyLayout(Context context, SharedPreferences prefs, String profilePrefix, Runnable releaseKeys) {
        super(context);
        this.prefs = prefs;
        this.profilePrefix = profilePrefix;
        this.releaseKeys = releaseKeys;
    }

    void addKey(int slot, View key, LayoutParams layout) {
        slots.put(key, slot);
        defaultSizes.put(key, layout.width);
        addView(key, layout);
    }

    void allowLock(View key) {
        lockable.add(key);
    }

    boolean locksOnTap(View key) {
        Boolean edited = draftLocks.get(key);
        return edited != null ? edited : !reset && prefs.getBoolean(prefix(key) + "lock", false);
    }

    private String prefix(View key) {
        return profilePrefix + (landscape ? "landscape." : "portrait.") + slots.get(key) + ".";
    }

    private int sizePercent(View key) {
        Integer edited = draftSizes.get(key);
        if (edited != null) return edited;
        return reset ? 100 : prefs.getInt(prefix(key) + "size", 100);
    }

    @Override protected void onMeasure(int widthSpec, int heightSpec) {
        int width = MeasureSpec.getSize(widthSpec), height = MeasureSpec.getSize(heightSpec);
        boolean wide = width > height;
        if (wide != landscape) {
            releaseKeys.run();
            if (sizeDialog != null) sizeDialog.dismiss();
            if (controls != null && (reset || !draft.isEmpty() || !draftSizes.isEmpty() || !draftLocks.isEmpty()))
                android.widget.Toast.makeText(getContext(), "已切换布局，未保存的调整已撤销",
                        android.widget.Toast.LENGTH_SHORT).show();
            draft.clear();
            draftSizes.clear();
            draftLocks.clear();
            grabs.clear();
            moved.clear();
            reset = false;
        }
        landscape = wide;
        for (View key : slots.keySet()) {
            LayoutParams layout = (LayoutParams) key.getLayoutParams();
            int size = Math.round(defaultSizes.get(key) * sizePercent(key) / 100f);
            layout.width = layout.height = Math.min(size, Math.min(width, height));
        }
        super.onMeasure(widthSpec, heightSpec);
    }

    @Override protected void onLayout(boolean changed, int left, int top, int right, int bottom) {
        super.onLayout(changed, left, top, right, bottom);
        for (View key : slots.keySet()) position(key);
    }

    private void position(View key) {
        PointF point = draft.get(key);
        String prefix = prefix(key);
        if (point == null && !reset && prefs.contains(prefix + "x") && prefs.contains(prefix + "y"))
            point = new PointF(prefs.getFloat(prefix + "x", 0), prefs.getFloat(prefix + "y", 0));
        int travelX = getWidth() - key.getWidth(), travelY = getHeight() - key.getHeight();
        float x = point == null ? Math.max(0, Math.min(travelX, key.getLeft())) : point.x * travelX;
        float y = point == null ? Math.max(0, Math.min(travelY, key.getTop())) : point.y * travelY;
        key.setTranslationX(x - key.getLeft());
        key.setTranslationY(y - key.getTop());
    }

    boolean editing() { return controls != null; }

    void beginEdit() {
        if (controls != null) return;
        setClickable(true);
        android.widget.Toast.makeText(getContext(), "拖动按键调整位置，轻点设置大小和按压方式",
                android.widget.Toast.LENGTH_SHORT).show();
        controls = new LinearLayout(getContext());
        addView(controls, new LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.CENTER_HORIZONTAL));
        command("重置", () -> {
            draft.clear();
            draftSizes.clear();
            draftLocks.clear();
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
                Boolean lock = draftLocks.get(key);
                if (lock != null) editor.putBoolean(prefix + "lock", lock);
                else if (reset) editor.remove(prefix + "lock");
                Integer size = draftSizes.get(key);
                if (size != null) editor.putInt(prefix + "size", size);
                else if (reset) editor.remove(prefix + "size");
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
        draftSizes.clear();
        draftLocks.clear();
        moved.clear();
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
                    if (!moved.contains(key) && Math.hypot(event.getX() - grab.x, event.getY() - grab.y)
                            <= ViewConfiguration.get(getContext()).getScaledTouchSlop()) {
                        if (event.getActionMasked() == MotionEvent.ACTION_UP) {
                            grabs.remove(key);
                            chooseSize(key);
                        }
                        break;
                    }
                    moved.add(key);
                    draft.put(key, new PointF(fraction(x, getWidth() - key.getWidth()),
                            fraction(y, getHeight() - key.getHeight())));
                    position(key);
                }
                if (event.getActionMasked() == MotionEvent.ACTION_UP) {
                    grabs.remove(key);
                    moved.remove(key);
                }
                break;
            case MotionEvent.ACTION_CANCEL:
                moved.remove(key);
                grabs.remove(key);
                break;
        }
        return true;
    }

    private void chooseSize(View key) {
        if (sizeDialog != null) return;
        String[] labels = new String[SIZES.length];
        int selected = -1;
        for (int i = 0; i < labels.length; i++) {
            labels[i] = SIZES[i] + "%";
            if (SIZES[i] == sizePercent(key)) selected = i;
        }
        AlertDialog.Builder builder = new AlertDialog.Builder(getContext())
                .setTitle(key.getContentDescription() + " · 按键大小")
                .setSingleChoiceItems(labels, selected, (dialog, index) -> {
                    draftSizes.put(key, SIZES[index]);
                    requestLayout();
                    dialog.dismiss();
                })
                .setNegativeButton("取消", null);
        if (lockable.contains(key)) {
            boolean lock = locksOnTap(key);
            builder.setNeutralButton(lock ? "改为按住生效" : "改为点按锁定",
                    (dialog, which) -> draftLocks.put(key, !lock));
        }
        sizeDialog = builder.create();
        sizeDialog.setOnDismissListener(dialog -> sizeDialog = null);
        sizeDialog.show();
    }

    @Override protected void onDetachedFromWindow() {
        if (sizeDialog != null) sizeDialog.dismiss();
        super.onDetachedFromWindow();
    }

    private static float fraction(float position, int travel) {
        return travel <= 0 ? 0 : Math.max(0, Math.min(1, position / travel));
    }
}
