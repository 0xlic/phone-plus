package com.lichen.paneo;

import android.os.Build;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.telephony.PhoneStateListener;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.Executor;

/**
 * Long-lived adb shell app_process helper that:
 * 1. Subscribes to Android TelephonyRegistry call-state broadcasts (zero polling).
 * 2. Executes TelecomManager actions (accept, end, silence, query) via ITelecomService.
 *
 * Wire protocol (UTF-8 lines, tab-delimited on stdout):
 *   READY\tpush|control
 *   STATE\t<0|1|2>\t<sanitized_number>
 *   RESULT\t<id>\t<ok|err>\t<detail>
 *
 * Stdin commands:
 *   ACCEPT <id>
 *   END <id>
 *   SILENCE <id>
 *   PING <id>
 *   QUIT
 */
public final class CallBridge {
    private static final String SHELL_PKG = "com.android.shell";
    private static final int DEFAULT_SUB_ID = Integer.MAX_VALUE;
    // TelephonyCallback.EVENT_LEGACY_CALL_STATE_CHANGED (aggregates call state + number across SIMs)
    private static final int EVENT_LEGACY_CALL_STATE_CHANGED = 36;
    private static final int EVENT_CALL_STATE_CHANGED = 6;
    // Legacy PhoneStateListener.LISTEN_CALL_STATE
    private static final int LISTEN_CALL_STATE = 0x00000020;

    private final PrintStream protocol;
    private Object telecomService;
    private Class<?> telecomInterface;
    private Object registryService;
    private Class<?> registryInterface;
    private Object registeredCallback;
    private String registeredMode;
    private HandlerThread listenerThread;

    private CallBridge(PrintStream protocol) {
        this.protocol = protocol;
    }

    public static void main(String[] args) {
        PrintStream protocol = System.out;
        System.setOut(System.err);
        int code = new CallBridge(protocol).run();
        System.exit(code);
    }

    private int run() {
        try {
            if (Looper.myLooper() == null) {
                Looper.prepareMainLooper();
            }
            initTelecom();
            boolean pushReady = initTelephonyPush();
            emit("READY\t" + (pushReady ? "push" : "control"));

            BufferedReader reader = new BufferedReader(
                    new InputStreamReader(System.in, StandardCharsets.UTF_8));
            String line;
            while ((line = reader.readLine()) != null) {
                line = line.trim();
                if (line.isEmpty()) {
                    continue;
                }
                if ("QUIT".equals(line)) {
                    break;
                }
                handleCommand(line);
            }
            return 0;
        } catch (Throwable t) {
            System.err.println("CallBridge: fatal: " + describe(t));
            return 1;
        } finally {
            unregisterTelephonyPush();
        }
    }

    private void initTelecom() {
        try {
            IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                    .getMethod("getService", String.class).invoke(null, "telecom");
            if (binder == null) {
                return;
            }
            telecomInterface = Class.forName("com.android.internal.telecom.ITelecomService");
            telecomService = Class.forName("com.android.internal.telecom.ITelecomService$Stub")
                    .getMethod("asInterface", IBinder.class).invoke(null, binder);
        } catch (Throwable t) {
            System.err.println("CallBridge: ITelecomService unavailable: " + describe(t));
        }
    }

    @SuppressWarnings("deprecation")
    private boolean initTelephonyPush() {
        try {
            IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                    .getMethod("getService", String.class).invoke(null, "telephony.registry");
            if (binder == null) {
                return false;
            }
            registryInterface = Class.forName("com.android.internal.telephony.ITelephonyRegistry");
            registryService = Class.forName("com.android.internal.telephony.ITelephonyRegistry$Stub")
                    .getMethod("asInterface", IBinder.class).invoke(null, binder);

            PhoneStateListener listener = createPhoneStateListener();
            Field callbackField = PhoneStateListener.class.getDeclaredField("callback");
            callbackField.setAccessible(true);
            Object callback = callbackField.get(listener);
            if (callback == null) {
                return false;
            }

            if (tryListenWithEventList(callback)) {
                registeredCallback = callback;
                registeredMode = "eventList";
                return true;
            }
            if (tryListenForSubscriber(callback)) {
                registeredCallback = callback;
                registeredMode = "subscriber";
                return true;
            }
            return false;
        } catch (Throwable t) {
            System.err.println("CallBridge: ITelephonyRegistry push unavailable: " + describe(t));
            return false;
        }
    }

    @SuppressWarnings("deprecation")
    private PhoneStateListener createPhoneStateListener() {
        if (Build.VERSION.SDK_INT >= 29) {
            Executor direct = new Executor() {
                @Override
                public void execute(Runnable command) {
                    command.run();
                }
            };
            return new PhoneStateListener(direct) {
                @Override
                public void onCallStateChanged(int state, String phoneNumber) {
                    emitState(state, phoneNumber);
                }
            };
        }
        listenerThread = new HandlerThread("paneo-call-listener");
        listenerThread.start();
        final PhoneStateListener[] holder = new PhoneStateListener[1];
        final Object lock = new Object();
        new android.os.Handler(listenerThread.getLooper()).post(new Runnable() {
            @Override
            public void run() {
                synchronized (lock) {
                    holder[0] = new PhoneStateListener() {
                        @Override
                        public void onCallStateChanged(int state, String phoneNumber) {
                            emitState(state, phoneNumber);
                        }
                    };
                    lock.notifyAll();
                }
            }
        });
        synchronized (lock) {
            while (holder[0] == null) {
                try {
                    lock.wait(1000);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
        }
        return holder[0];
    }

    private boolean tryListenWithEventList(Object callback) {
        try {
            Class<?> cbClass = Class.forName("com.android.internal.telephony.IPhoneStateListener");
            for (Method m : registryInterface.getDeclaredMethods()) {
                if (!"listenWithEventList".equals(m.getName())) {
                    continue;
                }
                Class<?>[] p = m.getParameterTypes();
                // Android 12+ (API 31+):
                // (boolean renounceFine, boolean renounceCoarse, int subId, String pkg, String featureId,
                //  IPhoneStateListener cb, int[] events, boolean notifyNow)
                if (p.length == 8 && p[0] == boolean.class && p[1] == boolean.class
                        && p[2] == int.class && p[3] == String.class && p[4] == String.class
                        && p[5].isAssignableFrom(cbClass) && p[6] == int[].class && p[7] == boolean.class) {
                    m.invoke(registryService, Boolean.TRUE, Boolean.TRUE, DEFAULT_SUB_ID,
                            SHELL_PKG, null, callback,
                            new int[]{EVENT_LEGACY_CALL_STATE_CHANGED, EVENT_CALL_STATE_CHANGED},
                            Boolean.TRUE);
                    return true;
                }
                // Variant without renounce flags (6 params)
                if (p.length == 6 && p[0] == int.class && p[1] == String.class && p[2] == String.class
                        && p[3].isAssignableFrom(cbClass) && p[4] == int[].class && p[5] == boolean.class) {
                    m.invoke(registryService, DEFAULT_SUB_ID, SHELL_PKG, null, callback,
                            new int[]{EVENT_LEGACY_CALL_STATE_CHANGED, EVENT_CALL_STATE_CHANGED},
                            Boolean.TRUE);
                    return true;
                }
            }
        } catch (Throwable t) {
            System.err.println("CallBridge: listenWithEventList failed: " + describe(t));
        }
        return false;
    }

    private boolean tryListenForSubscriber(Object callback) {
        try {
            Class<?> cbClass = Class.forName("com.android.internal.telephony.IPhoneStateListener");
            for (Method m : registryInterface.getDeclaredMethods()) {
                String name = m.getName();
                if (!"listenForSubscriber".equals(name) && !"listenForSubscriberWithFeature".equals(name)) {
                    continue;
                }
                Class<?>[] p = m.getParameterTypes();
                // (int subId, String pkg, String featureId, IPhoneStateListener cb, int events, boolean notifyNow)
                if (p.length == 6 && p[0] == int.class && p[1] == String.class && p[2] == String.class
                        && p[3].isAssignableFrom(cbClass) && p[4] == int.class && p[5] == boolean.class) {
                    m.invoke(registryService, DEFAULT_SUB_ID, SHELL_PKG, null, callback,
                            LISTEN_CALL_STATE, Boolean.TRUE);
                    return true;
                }
                // (int subId, String pkg, IPhoneStateListener cb, int events, boolean notifyNow)
                if (p.length == 5 && p[0] == int.class && p[1] == String.class
                        && p[2].isAssignableFrom(cbClass) && p[3] == int.class && p[4] == boolean.class) {
                    m.invoke(registryService, DEFAULT_SUB_ID, SHELL_PKG, callback,
                            LISTEN_CALL_STATE, Boolean.TRUE);
                    return true;
                }
            }
        } catch (Throwable t) {
            System.err.println("CallBridge: listenForSubscriber failed: " + describe(t));
        }
        return false;
    }

    private void unregisterTelephonyPush() {
        Object callback = registeredCallback;
        registeredCallback = null;
        if (callback != null && registryService != null && registryInterface != null) {
            try {
                Class<?> cbClass = Class.forName("com.android.internal.telephony.IPhoneStateListener");
                if ("eventList".equals(registeredMode)) {
                    for (Method m : registryInterface.getDeclaredMethods()) {
                        if (!"listenWithEventList".equals(m.getName())) {
                            continue;
                        }
                        Class<?>[] p = m.getParameterTypes();
                        if (p.length == 8 && p[5].isAssignableFrom(cbClass)) {
                            m.invoke(registryService, Boolean.TRUE, Boolean.TRUE, DEFAULT_SUB_ID,
                                    SHELL_PKG, null, callback, new int[0], Boolean.FALSE);
                            break;
                        }
                        if (p.length == 6 && p[3].isAssignableFrom(cbClass)) {
                            m.invoke(registryService, DEFAULT_SUB_ID, SHELL_PKG, null, callback,
                                    new int[0], Boolean.FALSE);
                            break;
                        }
                    }
                } else if ("subscriber".equals(registeredMode)) {
                    for (Method m : registryInterface.getDeclaredMethods()) {
                        String name = m.getName();
                        if (!"listenForSubscriber".equals(name) && !"listenForSubscriberWithFeature".equals(name)) {
                            continue;
                        }
                        Class<?>[] p = m.getParameterTypes();
                        if (p.length == 6 && p[3].isAssignableFrom(cbClass)) {
                            m.invoke(registryService, DEFAULT_SUB_ID, SHELL_PKG, null, callback, 0, Boolean.FALSE);
                            break;
                        }
                        if (p.length == 5 && p[2].isAssignableFrom(cbClass)) {
                            m.invoke(registryService, DEFAULT_SUB_ID, SHELL_PKG, callback, 0, Boolean.FALSE);
                            break;
                        }
                    }
                }
            } catch (Throwable ignored) {
                // Best-effort cleanup on exit.
            }
        }
        if (listenerThread != null) {
            listenerThread.quitSafely();
            listenerThread = null;
        }
    }

    private void handleCommand(String line) {
        int space = line.indexOf(' ');
        String verb = space > 0 ? line.substring(0, space) : line;
        String id = space > 0 ? sanitize(line.substring(space + 1).trim()) : "0";
        if (id.isEmpty()) {
            id = "0";
        }
        try {
            if ("ACCEPT".equals(verb)) {
                invokeTelecomAction("acceptRingingCall");
                emit("RESULT\t" + id + "\tok\taccepted");
            } else if ("END".equals(verb)) {
                Object res = invokeTelecomAction("endCall");
                boolean ended = !(res instanceof Boolean) || ((Boolean) res).booleanValue();
                emit("RESULT\t" + id + "\t" + (ended ? "ok\tended" : "err\tnot_in_call"));
            } else if ("SILENCE".equals(verb)) {
                invokeTelecomAction("silenceRinger");
                emit("RESULT\t" + id + "\tok\tsilenced");
            } else if ("PING".equals(verb)) {
                emit("RESULT\t" + id + "\tok\t" + queryTelecomSummary());
            } else {
                emit("RESULT\t" + id + "\terr\tunknown_command");
            }
        } catch (Throwable t) {
            emit("RESULT\t" + id + "\terr\t" + sanitize(describe(t)));
        }
    }

    private Object invokeTelecomAction(String methodName) throws Exception {
        if (telecomService == null || telecomInterface == null) {
            throw new IllegalStateException("telecom_unavailable");
        }
        try {
            Method m = telecomInterface.getMethod(methodName, String.class);
            return m.invoke(telecomService, SHELL_PKG);
        } catch (NoSuchMethodException ignored) {
            Method m = telecomInterface.getMethod(methodName);
            return m.invoke(telecomService);
        }
    }

    private String queryTelecomSummary() {
        if (telecomService == null || telecomInterface == null) {
            return "telecom_unavailable";
        }
        boolean ringing = false;
        boolean inCall = false;
        int state = -1;
        try {
            ringing = Boolean.TRUE.equals(
                    telecomInterface.getMethod("isRinging", String.class).invoke(telecomService, SHELL_PKG));
        } catch (Throwable ignored) {}
        try {
            inCall = Boolean.TRUE.equals(
                    telecomInterface.getMethod("isInCall", String.class, String.class)
                            .invoke(telecomService, SHELL_PKG, null));
        } catch (Throwable ignored) {
            try {
                inCall = Boolean.TRUE.equals(
                        telecomInterface.getMethod("isInCall", String.class)
                                .invoke(telecomService, SHELL_PKG));
            } catch (Throwable ignored2) {}
        }
        try {
            Object v = telecomInterface.getMethod("getCallStateUsingPackage", String.class, String.class)
                    .invoke(telecomService, SHELL_PKG, null);
            if (v instanceof Integer) {
                state = ((Integer) v).intValue();
            }
        } catch (Throwable ignored) {
            try {
                Object v = telecomInterface.getMethod("getCallState").invoke(telecomService);
                if (v instanceof Integer) {
                    state = ((Integer) v).intValue();
                }
            } catch (Throwable ignored2) {}
        }
        return (ringing ? "1" : "0") + "," + (inCall ? "1" : "0") + "," + state;
    }

    private void emitState(int state, String phoneNumber) {
        emit("STATE\t" + state + "\t" + sanitize(phoneNumber));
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
