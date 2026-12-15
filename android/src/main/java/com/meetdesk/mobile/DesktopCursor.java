package com.meetdesk.mobile;

import android.content.Context;
import android.graphics.*;
import android.util.LruCache;
import android.view.SurfaceView;
import android.view.View;

import hbb.MessageOuterClass.CursorData;

import java.io.IOException;

/** Draws the host cursor over video that carries the cursor separately. */
final class DesktopCursor extends View {
    private final SurfaceView video;
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);
    private final Path arrow = new Path();
    private final LruCache<Long, Shape> shapes =
            new LruCache<Long, Shape>(1024 * 1024) {
                @Override
                protected int sizeOf(Long id, Shape shape) {
                    return shape.bitmap.getByteCount();
                }
            };

    private static final class Shape {
        final Bitmap bitmap;
        final int hotX, hotY;

        Shape(Bitmap bitmap, int hotX, int hotY) {
            this.bitmap = bitmap;
            this.hotX = hotX;
            this.hotY = hotY;
        }
    }

    private Shape shape;
    private final Position position = new Position();

    static final class Position {
        float x = .5f, y = .5f;

        boolean onScreen() {
            return x >= 0 && x <= 1 && y >= 0 && y <= 1;
        }

        void anchor(Position host, boolean held) {
            if (held || !host.onScreen()) return;
            x = host.x;
            y = host.y;
        }
    }

    private int remoteWidth, remoteHeight;
    private boolean positioned, visibleCursor = true;

    DesktopCursor(Context context, SurfaceView video) {
        super(context);
        this.video = video;
        arrow.moveTo(0, 0);
        arrow.lineTo(0, 16);
        arrow.lineTo(4, 12);
        arrow.lineTo(7, 18);
        arrow.lineTo(10, 17);
        arrow.lineTo(7, 11);
        arrow.lineTo(13, 11);
        arrow.close();
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
    }

    synchronized void position(float x, float y) {
        position.x = x;
        position.y = y;
        positioned = true;
        postInvalidateOnAnimation();
    }

    synchronized void anchor(Position stroke, boolean held) {
        stroke.anchor(position, held);
    }

    synchronized void resetPosition() {
        positioned = false;
        position.x = position.y = .5f;
        postInvalidateOnAnimation();
    }

    synchronized void display(int w, int h, boolean visible) {
        remoteWidth = w;
        remoteHeight = h;
        visibleCursor = visible;
        postInvalidateOnAnimation();
    }

    void define(CursorData data) {
        int w = data.getWidth(), h = data.getHeight();
        if (w < 1 || w > 256 || h < 1 || h > 256) return;
        try {
            byte[] rgba = ToolData.decode(data.getColors(), true);
            if (rgba.length != 4 * w * h) return;
            int[] pixels = new int[w * h];
            for (int i = 0; i < pixels.length; i++) {
                int p = 4 * i;
                pixels[i] =
                        Color.argb(
                                rgba[p + 3] & 255,
                                rgba[p] & 255,
                                rgba[p + 1] & 255,
                                rgba[p + 2] & 255);
            }
            Shape next =
                    new Shape(
                            Bitmap.createBitmap(pixels, w, h, Bitmap.Config.ARGB_8888),
                            data.getHotx(),
                            data.getHoty());
            synchronized (this) {
                shapes.put(data.getId(), next);
                shape = next;
            }
            postInvalidateOnAnimation();
        } catch (IOException ignored) {
        }
    }

    synchronized void select(long id) {
        shape = shapes.get(id);
        postInvalidateOnAnimation();
    }

    // One physical pixel per unit minimum, 18dp total height maximum.
    static float arrowScale(float videoScale, float density) {
        return Math.max(1f, Math.min(videoScale, density));
    }

    @Override
    protected synchronized void onDraw(Canvas c) {
        if (!visibleCursor || !positioned || !position.onScreen() || remoteWidth <= 0)
            return;
        float xScale = (float) video.getWidth() / remoteWidth;
        float yScale = (float) video.getHeight() / remoteHeight;
        c.save();
        c.clipRect(video.getLeft(), video.getTop(), video.getRight(), video.getBottom());
        c.translate(video.getLeft() + position.x * video.getWidth(),
                video.getTop() + position.y * video.getHeight());
        if (shape != null) {
            c.scale(xScale, yScale);
            c.translate(-shape.hotX, -shape.hotY);
            paint.setStyle(Paint.Style.FILL);
            paint.setColor(Color.WHITE);
            c.drawBitmap(
                    shape.bitmap,
                    null,
                    new Rect(0, 0, shape.bitmap.getWidth(), shape.bitmap.getHeight()),
                    paint);
        } else {
            float scale = arrowScale(xScale, getResources().getDisplayMetrics().density);
            c.scale(scale, scale);
            paint.setStyle(Paint.Style.FILL);
            paint.setColor(Color.WHITE);
            c.drawPath(arrow, paint);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(1);
            paint.setColor(Color.BLACK);
            c.drawPath(arrow, paint);
        }
        c.restore();
    }
}
