package com.meetdesk.mobile;

import android.content.Context;
import android.view.View;
import android.view.ViewGroup;
import android.widget.ArrayAdapter;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.function.IntFunction;

/** Keeps open session menus in sync as the stream starts, stops or falls back. */
final class KernelMenu {
    private final ArrayList<Runnable> listeners = new ArrayList<>();

    void watch(View view, Runnable refresh) {
        if (view.isAttachedToWindow()) listeners.add(refresh);
        view.addOnAttachStateChangeListener(new View.OnAttachStateChangeListener() {
            public void onViewAttachedToWindow(View v) {
                listeners.add(refresh);
                refresh.run();
            }
            public void onViewDetachedFromWindow(View v) {
                listeners.remove(refresh);
            }
        });
        refresh.run();
    }

    void refresh() {
        for (Runnable refresh : listeners) refresh.run();
    }

    static final class Options extends ArrayAdapter<String> {
        private final IntFunction<String> reason;
        private final String[] reasons;

        Options(Context context, String[] labels, IntFunction<String> reason) {
            super(context, android.R.layout.select_dialog_item, labels);
            this.reason = reason;
            reasons = new String[labels.length];
            refresh();
        }

        void refresh() {
            boolean changed = false;
            for (int i = 0; i < reasons.length; i++) {
                String message = reason.apply(i);
                if (!message.equals(reasons[i])) {
                    reasons[i] = message;
                    changed = true;
                }
            }
            if (changed) notifyDataSetChanged();
        }

        @Override public boolean areAllItemsEnabled() { return false; }
        @Override public boolean isEnabled(int index) { return reasons[index].isEmpty(); }

        @Override public View getView(int index, View recycled, ViewGroup parent) {
            TextView row = (TextView) super.getView(index, recycled, parent);
            String message = reasons[index];
            row.setEnabled(message.isEmpty());
            row.setSingleLine(false);
            row.setText(message.isEmpty() ? getItem(index) : getItem(index) + "（" + message + "）");
            return row;
        }
    }
}
