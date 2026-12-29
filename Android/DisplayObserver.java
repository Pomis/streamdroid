package dev.pomisoft.streamdroid;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.os.Handler;
import android.os.Looper;
import android.view.Display;

import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.lang.reflect.Method;

// A shell process, scoped to one mirror. It never turns a screen on or
// changes Android settings. A separate display ID needs a new scrcpy session.
public final class DisplayObserver implements DisplayManager.DisplayListener {
    private final DisplayManager manager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final DataOutputStream output = new DataOutputStream(System.out);
    private final Method type = Display.class.getMethod("getType");
    private final int internal = Display.class.getField("TYPE_INTERNAL").getInt(null);
    private int last = -2;

    private DisplayObserver(Context context) throws ReflectiveOperationException {
        manager = context.getSystemService(DisplayManager.class);
    }

    // Prefer the main panel if Android briefly lights both. Never guess
    // between two secondary panels, or follow a private or external display.
    static final class Panels {
        private int count;
        private int selected = -1;

        void add(int id, boolean builtIn, int state, int flags) {
            if (!builtIn || state != Display.STATE_ON || (flags & Display.FLAG_PRIVATE) != 0) return;
            if (count++ == 0 || id == Display.DEFAULT_DISPLAY) selected = id;
        }

        int active() {
            return count == 1 || selected == Display.DEFAULT_DISPLAY ? selected : -1;
        }
    }

    private int active() throws ReflectiveOperationException {
        Panels panels = new Panels();
        for (Display display : manager.getDisplays()) {
            panels.add(display.getDisplayId(), (int) type.invoke(display) == internal,
                    display.getState(), display.getFlags());
        }
        return panels.active();
    }

    private void report() {
        try {
            int id = active();
            if (id == last) return;
            last = id;
            output.writeBytes("SDP1");
            output.writeInt(id);
            output.flush();
        } catch (ReflectiveOperationException | IOException | RuntimeException error) {
            System.exit(1);
        }
    }

    private final Runnable publish = this::report;
    private void changed() {
        // Several added/removed/power callbacks may describe the same handoff.
        if (!handler.hasCallbacks(publish)) handler.postDelayed(publish, 250);
    }

    @Override public void onDisplayAdded(int id) { changed(); }
    @Override public void onDisplayRemoved(int id) { changed(); }
    @Override public void onDisplayChanged(int id) { changed(); }

    @SuppressWarnings("deprecation")
    public static void main(String[] args) throws Exception {
        new File(args[0]).delete();
        if (android.os.Build.VERSION.SDK_INT < 29) return;
        Looper.prepareMainLooper();
        // app_process has no application Context. If the device restricts
        // these APIs, exit and leave scrcpy mirroring the default display.
        Class<?> thread = Class.forName("android.app.ActivityThread");
        Object system = thread.getMethod("systemMain").invoke(null);
        Context context = (Context) thread.getMethod("getSystemContext").invoke(system);
        DisplayObserver observer = new DisplayObserver(context);
        observer.manager.registerDisplayListener(observer, observer.handler);
        observer.report();
        Thread input = new Thread(() -> {
            try { System.in.read(); } catch (IOException ignored) { }
            System.exit(0);
        });
        input.setDaemon(true);
        input.start();
        Looper.loop();
    }
}
