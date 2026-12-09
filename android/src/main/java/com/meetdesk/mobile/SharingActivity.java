package com.meetdesk.mobile;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.os.Bundle;
import android.view.View;
import android.widget.Button;
import android.widget.TextView;

/** Opens sharing controls over the current page without replacing a remote session. */
public final class SharingActivity extends Activity {
    private AlertDialog controls;
    private final Runnable refresh = this::refreshControls;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        if (ShareService.sharingStatus().isEmpty()) {
            finish();
            return;
        }
        controls = new AlertDialog.Builder(this, android.R.style.Theme_Material_Light_Dialog_Alert)
                .setTitle("本机屏幕共享")
                .setMessage(ShareService.sharingStatus())
                .setPositiveButton("完成", (dialog, which) -> finish())
                .setNegativeButton("停止共享", (dialog, which) ->
                        stopService(new Intent(this, ShareService.class)))
                .setNeutralButton("关闭远程输入", null)
                .setOnDismissListener(dialog -> finish())
                .show();
        TextView status = controls.findViewById(android.R.id.message);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        controls.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(view ->
                startService(new Intent(this, ShareService.class).setAction("viewOnly")));
    }

    @Override
    protected void onStart() {
        super.onStart();
        ShareService.observe(refresh);
    }

    private void refreshControls() {
        if (controls == null || isFinishing()) return;
        String status = ShareService.sharingStatus();
        if (status.isEmpty()) {
            finish();
            return;
        }
        TextView message = controls.findViewById(android.R.id.message);
        if (!status.contentEquals(message.getText())) controls.setMessage(status);
        Button input = controls.getButton(AlertDialog.BUTTON_NEUTRAL);
        input.setVisibility(ShareService.canDisableInput() ? View.VISIBLE : View.GONE);
    }

    @Override
    protected void onStop() {
        ShareService.removeObserver(refresh);
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        if (controls != null) {
            controls.setOnDismissListener(null);
            controls.dismiss();
        }
        super.onDestroy();
    }
}
