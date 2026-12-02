package com.meetdesk.mobile;

import android.graphics.Color;
import android.text.Layout;
import android.text.Spannable;
import android.text.style.BackgroundColorSpan;
import android.view.Gravity;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.SearchView;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

final class OutputSearch extends LinearLayout {
    private final TextView output, count;
    private final ScrollView scroll;
    private final Button previous, next;
    private final ArrayList<Integer> matches = new ArrayList<>();
    private final BackgroundColorSpan highlight = new BackgroundColorSpan(Color.rgb(255, 214, 102));
    private int current, length;

    OutputSearch(MainActivity ui, TextView output, ScrollView scroll) {
        super(ui);
        this.output = output;
        this.scroll = scroll;
        setGravity(Gravity.CENTER_VERTICAL);
        SearchView search = new SearchView(ui);
        search.setQueryHint("查找终端输出");
        search.setContentDescription("查找终端输出");
        addView(search, new LayoutParams(0, -2, 1));
        count = new TextView(ui);
        addView(count);
        previous = ui.button("↑", () -> move(-1));
        next = ui.button("↓", () -> move(1));
        previous.setContentDescription("上一处匹配");
        next.setContentDescription("下一处匹配");
        for (Button button : new Button[]{previous, next}) {
            button.setPadding(0, 0, 0, 0);
            addView(button, new LayoutParams(ui.dp(48), ui.dp(48)));
        }
        search.setOnQueryTextListener(new SearchView.OnQueryTextListener() {
            public boolean onQueryTextChange(String query) {
                find(query);
                return true;
            }
            public boolean onQueryTextSubmit(String query) {
                search.clearFocus();
                move(1);
                return true;
            }
        });
        find("");
    }

    private void find(String query) {
        matches.clear();
        length = query.length();
        if (length > 0) {
            Matcher matcher = Pattern.compile(query, Pattern.LITERAL | Pattern.CASE_INSENSITIVE
                    | Pattern.UNICODE_CASE).matcher(output.getText());
            while (matcher.find()) matches.add(matcher.start());
        }
        current = 0;
        showMatch();
    }

    private void move(int step) {
        if (matches.isEmpty()) return;
        current = Math.floorMod(current + step, matches.size());
        showMatch();
    }

    private void showMatch() {
        Spannable text = (Spannable) output.getText();
        text.removeSpan(highlight);
        count.setText(length == 0 ? "" : matches.isEmpty() ? "无匹配" : (current + 1) + "/" + matches.size());
        for (Button button : new Button[]{previous, next})
            button.setVisibility(matches.size() > 1 ? VISIBLE : GONE);
        if (matches.isEmpty()) return;
        int start = matches.get(current);
        text.setSpan(highlight, start, start + length, Spannable.SPAN_EXCLUSIVE_EXCLUSIVE);
        scroll.post(() -> {
            Layout layout = output.getLayout();
            if (layout != null && text.getSpanStart(highlight) == start)
                scroll.scrollTo(0, layout.getLineTop(layout.getLineForOffset(start)));
        });
    }
}
