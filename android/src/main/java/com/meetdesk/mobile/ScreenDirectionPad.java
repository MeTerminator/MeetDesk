package com.meetdesk.mobile;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.view.View;

/** A touchpad for eight digital directions. Both axes are normalized around the center. */
final class ScreenDirectionPad extends View {
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private float thumbX;
    private float thumbY;

    ScreenDirectionPad(Context context) {
        super(context);
        setContentDescription("八向方向盘");
    }

    void moveThumb(float x, float y) {
        float divisor = Math.max(1, (float) Math.hypot(x, y));
        thumbX = x / divisor;
        thumbY = y / divisor;
        invalidate();
    }

    @Override protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        float radius = Math.min(getWidth(), getHeight()) / 2f;
        canvas.save();
        canvas.translate(getWidth() / 2f, getHeight() / 2f);
        paint.setColor(0xaa374351);
        canvas.drawCircle(0, 0, radius, paint);
        paint.setColor(0xffdbe4ee);
        paint.setStrokeWidth(radius * .04f);
        for (int i = 0; i < 4; i++) {
            canvas.drawLine(-radius * .13f, -radius * .71f, 0, -radius * .84f, paint);
            canvas.drawLine(0, -radius * .84f, radius * .13f, -radius * .71f, paint);
            canvas.rotate(90);
        }
        paint.setColor(0xeedbe4ee);
        canvas.drawCircle(radius * .62f * thumbX, radius * .62f * thumbY, radius * .28f, paint);
        canvas.restore();
    }
}
