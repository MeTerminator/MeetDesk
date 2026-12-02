package com.meetdesk.mobile;

import android.os.Build;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.SearchView;

final class FileFilterLayout {
    private static final int IME_FLAGS = EditorInfo.IME_FLAG_NO_FULLSCREEN | EditorInfo.IME_FLAG_NO_EXTRACT_UI;

    static void arrange(LinearLayout picker, View searchBar, EditText editor, View results, View... surroundingControls) {
        editor.setImeOptions(EditorInfo.IME_ACTION_DONE | IME_FLAGS);
        editor.setOnFocusChangeListener((v, focused) -> picker.requestApplyInsets());
        apply(picker, searchBar, results, surroundingControls);
    }

    static void arrange(LinearLayout picker, SearchView search, View results, View... surroundingControls) {
        search.setImeOptions(search.getImeOptions() | IME_FLAGS);
        search.setOnQueryTextFocusChangeListener((v, focused) -> picker.requestApplyInsets());
        apply(picker, search, results, surroundingControls);
    }

    private static void apply(LinearLayout picker, View searchBar, View results, View... surroundingControls) {
        if (Build.VERSION.SDK_INT < 30) return;
        picker.setOnApplyWindowInsetsListener((v, insets) -> {
            boolean compact = searchBar.hasFocus() && searchBar.getVisibility() == View.VISIBLE
                    && picker.getResources().getConfiguration().orientation
                    == android.content.res.Configuration.ORIENTATION_LANDSCAPE
                    && insets.isVisible(android.view.WindowInsets.Type.ime());
            int orientation = compact ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL;
            if (picker.getOrientation() != orientation) {
                picker.setOrientation(orientation);
                searchBar.setLayoutParams(compact ? new LinearLayout.LayoutParams(0, -2, 1)
                        : new LinearLayout.LayoutParams(-1, -2));
                results.setLayoutParams(compact ? new LinearLayout.LayoutParams(0, -1, 2)
                        : new LinearLayout.LayoutParams(-1, 0, 1));
                for (View control : surroundingControls)
                    control.setVisibility(compact ? View.GONE : View.VISIBLE);
            }
            return insets;
        });
        picker.requestApplyInsets();
    }
}
