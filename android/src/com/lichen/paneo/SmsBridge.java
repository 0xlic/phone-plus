package com.lichen.paneo;

import android.database.ContentObserver;
import android.net.Uri;
import android.os.Build;
import android.os.IBinder;
import android.os.Looper;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;

/**
 * Long-lived adb shell app_process helper that subscribes to {@code content://sms}
 * changes via {@code IContentService.registerContentObserver} so macOS receives
 * zero-polling push notifications the moment an SMS is stored.
 *
 * Wire protocol (UTF-8 lines, tab-delimited on stdout):
 *   READY\tpush|unavailable
 *   CHANGE\t<uri>
 *
 * Stdin commands:
 *   QUIT
 */
public final class SmsBridge {
    private static final Uri SMS_URI = Uri.parse("content://sms");
    private static final int USER_OWNER = 0;

    private final PrintStream protocol;
    private Object contentService;
    private Class<?> contentServiceInterface;
    private Object registeredObserver;

    private SmsBridge(PrintStream protocol) {
        this.protocol = protocol;
    }

    public static void main(String[] args) {
        PrintStream protocol = System.out;
        System.setOut(System.err);
        int code = new SmsBridge(protocol).run();
        System.exit(code);
    }

    private int run() {
        try {
            if (Looper.myLooper() == null) {
                Looper.prepareMainLooper();
            }
            boolean pushReady = registerSmsObserver();
            emit("READY\t" + (pushReady ? "push" : "unavailable"));
            if (!pushReady) {
                return 0;
            }

            BufferedReader reader = new BufferedReader(
                    new InputStreamReader(System.in, StandardCharsets.UTF_8));
            String line;
            while ((line = reader.readLine()) != null) {
                if ("QUIT".equals(line.trim())) {
                    break;
                }
            }
            return 0;
        } catch (Throwable t) {
            System.err.println("SmsBridge: fatal: " + describe(t));
            return 1;
        } finally {
            unregisterSmsObserver();
        }
    }

    private boolean registerSmsObserver() {
        try {
            IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                    .getMethod("getService", String.class).invoke(null, "content");
            if (binder == null) {
                return false;
            }
            contentServiceInterface = Class.forName("android.content.IContentService");
            contentService = Class.forName("android.content.IContentService$Stub")
                    .getMethod("asInterface", IBinder.class).invoke(null, binder);
            Class<?> observerInterface = Class.forName("android.database.IContentObserver");

            ContentObserver observer = new ContentObserver(null) {
                @Override
                public void onChange(boolean selfChange) {
                    emitChange(null);
                }

                @Override
                public void onChange(boolean selfChange, Uri uri) {
                    emitChange(uri);
                }
            };

            Method getObserver = ContentObserver.class.getMethod("getContentObserver");
            Object iObserver = getObserver.invoke(observer);
            if (iObserver == null) {
                return false;
            }

            if (tryRegisterObserver(observerInterface, iObserver)) {
                registeredObserver = iObserver;
                return true;
            }
            return false;
        } catch (Throwable t) {
            System.err.println("SmsBridge: registerContentObserver failed: " + describe(t));
            return false;
        }
    }

    private boolean tryRegisterObserver(Class<?> observerInterface, Object iObserver) {
        try {
            for (Method m : contentServiceInterface.getDeclaredMethods()) {
                if (!"registerContentObserver".equals(m.getName())) {
                    continue;
                }
                Class<?>[] p = m.getParameterTypes();
                // API 26+: (Uri, boolean, IContentObserver, int userHandle, int targetSdkVersion)
                if (p.length == 5 && p[0] == Uri.class && p[1] == boolean.class
                        && p[2].isAssignableFrom(observerInterface)
                        && p[3] == int.class && p[4] == int.class) {
                    m.invoke(contentService, SMS_URI, Boolean.TRUE, iObserver,
                            USER_OWNER, Build.VERSION.SDK_INT);
                    return true;
                }
                // API 23-25: (Uri, boolean, IContentObserver, int userHandle)
                if (p.length == 4 && p[0] == Uri.class && p[1] == boolean.class
                        && p[2].isAssignableFrom(observerInterface) && p[3] == int.class) {
                    m.invoke(contentService, SMS_URI, Boolean.TRUE, iObserver, USER_OWNER);
                    return true;
                }
                // Legacy 3-arg fallback: (Uri, boolean, IContentObserver)
                if (p.length == 3 && p[0] == Uri.class && p[1] == boolean.class
                        && p[2].isAssignableFrom(observerInterface)) {
                    m.invoke(contentService, SMS_URI, Boolean.TRUE, iObserver);
                    return true;
                }
            }
        } catch (Throwable t) {
            System.err.println("SmsBridge: registerContentObserver invoke failed: " + describe(t));
        }
        return false;
    }

    private void unregisterSmsObserver() {
        Object observer = registeredObserver;
        registeredObserver = null;
        if (observer == null || contentService == null || contentServiceInterface == null) {
            return;
        }
        try {
            Class<?> observerInterface = Class.forName("android.database.IContentObserver");
            for (Method m : contentServiceInterface.getDeclaredMethods()) {
                if (!"unregisterContentObserver".equals(m.getName())) {
                    continue;
                }
                Class<?>[] p = m.getParameterTypes();
                if (p.length == 1 && p[0].isAssignableFrom(observerInterface)) {
                    m.invoke(contentService, observer);
                    break;
                }
            }
        } catch (Throwable ignored) {
            // Best-effort cleanup on exit.
        }
    }

    private void emitChange(Uri uri) {
        emit("CHANGE\t" + sanitize(uri == null ? "" : uri.toString()));
    }

    private synchronized void emit(String line) {
        protocol.println(line);
        protocol.flush();
    }

    private static String sanitize(String raw) {
        if (raw == null || raw.isEmpty()) {
            return "";
        }
        return raw.replace('\t', ' ').replace('\r', ' ').replace('\n', ' ').trim();
    }

    private static String describe(Throwable t) {
        Throwable cause = (t instanceof InvocationTargetException && t.getCause() != null)
                ? t.getCause() : t;
        String msg = cause.getMessage();
        return msg == null || msg.isEmpty()
                ? cause.getClass().getSimpleName()
                : cause.getClass().getSimpleName() + ": " + msg;
    }
}
