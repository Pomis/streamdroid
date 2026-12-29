package dev.pomisoft.streamdroid.benchmark;

import android.app.Activity;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.os.Bundle;
import android.view.MotionEvent;
import android.view.View;

// An input-driven pattern. No timer or animation can advance the counter.
public final class MarkerActivity extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().setDecorFitsSystemWindows(false);
        View marker = new Marker();
        marker.setKeepScreenOn(true);
        marker.setContentDescription("StreamDroid benchmark. Tap or drag to update the marker.");
        marker.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        marker.setClickable(true);
        setContentView(marker);
    }

    private final class Marker extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private int sequence;
        private float position = 0.5f;
        private boolean dragging;

        Marker() { super(MarkerActivity.this); }

        @Override public boolean onTouchEvent(MotionEvent event) {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN:
                    dragging = event.getX() > getWidth() / 2f;
                    break;
                case MotionEvent.ACTION_MOVE:
                    if (!dragging || position == event.getY() / getHeight()) return true;
                    break;
                default:
                    return true;
            }
            position = event.getY() / getHeight();
            sequence = (sequence + 1) & 255;
            invalidate();
            return true;
        }

        @Override protected void onDraw(Canvas canvas) {
            float w = getWidth(), h = getHeight();
            canvas.drawColor(0xff0c151c);
            paint.setTextAlign(Paint.Align.CENTER);
            paint.setTextSize(w / 18);
            paint.setColor(Color.WHITE);
            canvas.drawText("StreamDroid benchmark", w / 2, h * 0.2f, paint);
            paint.setColor(0xff63dbaf);
            canvas.drawRoundRect(w * 0.15f, h * position - w / 16,
                    w * 0.85f, h * position + w / 16, w / 16, w / 16, paint);

            // Signature and counter, then the complement. The Mac samples
            // both rows so overlays and unrelated frames cannot count as hits.
            int word = 0xd300 | sequence;
            for (int bit = 0; bit < 16; bit++) {
                float x = w * (0.1f + bit * 0.05f);
                boolean on = (word & (1 << bit)) != 0;
                paint.setColor(on ? Color.WHITE : Color.BLACK);
                canvas.drawRect(x, h * 0.46f, x + w * 0.05f, h * 0.5f, paint);
                paint.setColor(on ? Color.BLACK : Color.WHITE);
                canvas.drawRect(x, h * 0.5f, x + w * 0.05f, h * 0.54f, paint);
            }
        }
    }
}
