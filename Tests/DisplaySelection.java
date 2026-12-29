package dev.pomisoft.streamdroid;

import android.view.Display;

// Exercise the same selection logic used by the on-device listener against
// synthetic Android display lists. Requires only the SDK stubs and a JDK.
public final class DisplaySelection {
    public static void main(String[] args) {
        DisplayObserver.Panels panels = new DisplayObserver.Panels();
        panels.add(0, true, Display.STATE_OFF, 0);
        panels.add(4, false, Display.STATE_ON, 0);
        panels.add(7, true, Display.STATE_ON, Display.FLAG_PRIVATE);
        panels.add(9, true, Display.STATE_DOZE, 0);
        assert panels.active() == -1;
        panels.add(1, true, Display.STATE_ON, 0);
        assert panels.active() == 1;
        panels.add(0, true, Display.STATE_ON, 0);
        assert panels.active() == 0;

        panels = new DisplayObserver.Panels();
        panels.add(0, true, Display.STATE_ON, 0);
        panels.add(1, true, Display.STATE_ON, 0);
        assert panels.active() == 0;

        panels = new DisplayObserver.Panels();
        panels.add(1, true, Display.STATE_ON, 0);
        panels.add(2, true, Display.STATE_ON, 0);
        assert panels.active() == -1;
        System.out.println("Display selection, sleep, handoff and ambiguity passed");
    }
}
