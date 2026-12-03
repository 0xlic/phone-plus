package com.lichen.paneo;

import android.os.Bundle;
import android.os.IBinder;

/** Ask the window manager to engage the keyguard immediately, including when the panel is dark. */
public final class LockScreen {
    public static void main(String[] args) throws Exception {
        IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                .getMethod("getService", String.class).invoke(null, "window");
        Object window = Class.forName("android.view.IWindowManager$Stub")
                .getMethod("asInterface", IBinder.class).invoke(null, binder);
        Class.forName("android.view.IWindowManager")
                .getMethod("lockNow", Bundle.class).invoke(window, (Bundle) null);
    }
}
