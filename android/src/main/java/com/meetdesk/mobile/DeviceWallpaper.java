package com.meetdesk.mobile;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.net.Uri;
import android.view.Gravity;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.TextView;
import java.security.MessageDigest;
import java.util.Base64;

final class DeviceWallpaper extends FrameLayout {
    private final ImageView cover;

    DeviceWallpaper(MainActivity activity, Runnable enter) {
        super(activity);
        setBackground(activity.rounded(0xff142b3e, 18));
        setClipToOutline(true);
        cover = new ImageView(activity);
        cover.setScaleType(ImageView.ScaleType.CENTER_CROP);
        addView(cover, new LayoutParams(-1, -1));
        View shade = new View(activity);
        shade.setBackground(new android.graphics.drawable.GradientDrawable(
                android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,
                new int[]{0x00000000, 0x10102030, 0xbd0c1828}));
        addView(shade, new LayoutParams(-1, -1));
        TextView action = new TextView(activity);
        action.setTextColor(0xff15283d);
        action.setTextSize(15);
        action.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        action.setText("进入桌面");
        action.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        action.setGravity(Gravity.CENTER);
        action.setBackground(activity.rounded(Color.WHITE, 24));
        action.setMinWidth(activity.dp(132));
        action.setMinHeight(activity.dp(44));
        action.setPadding(activity.dp(14), activity.dp(4), activity.dp(14), activity.dp(4));
        LayoutParams enterButton = new LayoutParams(-2, -2, Gravity.BOTTOM | Gravity.START);
        enterButton.bottomMargin = activity.dp(16);
        enterButton.setMarginStart(activity.dp(16));
        addView(action, enterButton);
        setFocusable(true);
        setContentDescription("进入桌面");
        setOnClickListener(v -> enter.run());
    }

    void setWallpaper(Bitmap bitmap) {
        cover.setImageBitmap(bitmap);
    }

    static Bitmap fetch(Account account, String id, String version) throws Exception {
        String data = account.call("GET", "devices/" + Uri.encode(id) + "/wallpaper", null);
        byte[] jpeg = Base64.getDecoder().decode(data);
        StringBuilder digest = new StringBuilder(64);
        for (byte b : MessageDigest.getInstance("SHA-256").digest(jpeg)) {
            digest.append(Character.forDigit((b & 0xff) >>> 4, 16));
            digest.append(Character.forDigit(b & 15, 16));
        }
        if (!version.contentEquals(digest)) return null;
        BitmapFactory.Options size = new BitmapFactory.Options();
        size.inJustDecodeBounds = true;
        BitmapFactory.decodeByteArray(jpeg, 0, jpeg.length, size);
        if (size.outWidth < 1 || size.outWidth > 640 || size.outHeight < 1 || size.outHeight > 640
                || !"image/jpeg".equals(size.outMimeType)) return null;
        return BitmapFactory.decodeByteArray(jpeg, 0, jpeg.length);
    }

    @Override
    protected void onMeasure(int widthSpec, int heightSpec) {
        int windowHeight = Math.round(getResources().getConfiguration().screenHeightDp
                * getResources().getDisplayMetrics().density);
        if (windowHeight <= 0) windowHeight = getResources().getDisplayMetrics().heightPixels;
        int width = MeasureSpec.getSize(widthSpec);
        int height = Math.min(Math.round(width * 9f / 16), windowHeight / 2);
        super.onMeasure(widthSpec, MeasureSpec.makeMeasureSpec(resolveSize(height, heightSpec), MeasureSpec.EXACTLY));
    }
}
