package com.lichen.phoneplus;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.res.Resources;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.AdaptiveIconDrawable;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.os.Looper;
import android.util.Base64;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.lang.reflect.InvocationTargetException;
import java.util.regex.Pattern;

/** Reads Android package icons through adb shell app_process, without installing an APK. */
public final class IconReader {
    private static final int SIZE = 256;
    private static final int MIN_API = 23;
    private static final Pattern PACKAGE_NAME =
            Pattern.compile("[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)*");

    private IconReader() {}

    public static void main(String[] args) {
        // Keep any framework Java diagnostics out of the stdout wire protocol.
        PrintStream protocol = System.out;
        System.setOut(System.err);
        System.exit(run(args, protocol));
    }

    private static int run(String[] args, PrintStream protocol) {
        if (args.length == 0) {
            System.err.println("Usage: IconReader PACKAGE [PACKAGE ...]");
            return 2;
        }
        for (int i = 0; i < args.length; i++) {
            String name = args[i];
            if (name.length() > 255 || !PACKAGE_NAME.matcher(name).matches()) {
                System.err.println("IconReader: invalid package at argument " + (i + 1));
                return 2;
            }
        }
        if (Build.VERSION.SDK_INT < MIN_API) {
            System.err.println("IconReader: requires Android API " + MIN_API + " or later");
            return 1;
        }

        PackageManager packages;
        try {
            packages = getPackageManager();
        } catch (ReflectiveOperationException | RuntimeException | LinkageError e) {
            Throwable cause = e instanceof InvocationTargetException && e.getCause() != null
                    ? e.getCause() : e;
            System.err.println("IconReader: Android context unavailable ("
                    + cause.getClass().getSimpleName() + ")");
            return 1;
        }

        for (String name : args) {
            try {
                String png = renderPackageIcon(packages, name);
                protocol.println(name + '\t' + png);
                if (protocol.checkError()) {
                    System.err.println("IconReader: could not write stdout");
                    return 1;
                }
            } catch (PackageManager.NameNotFoundException e) {
                System.err.println("IconReader: " + name + ": package not found");
            } catch (RuntimeException | LinkageError e) {
                System.err.println("IconReader: " + name + ": icon unavailable ("
                        + e.getClass().getSimpleName() + ")");
            }
        }
        return 0;
    }

    @SuppressWarnings("deprecation")
    private static PackageManager getPackageManager() throws ReflectiveOperationException {
        if (Looper.myLooper() == null) {
            Looper.prepareMainLooper();
        }
        // app_process does not launch an Application. Let Android create its system resource
        // context here; only the bootstrap uses hidden APIs, and this does not change shell UID.
        Class<?> activityThread = Class.forName("android.app.ActivityThread");
        Object thread = activityThread.getMethod("systemMain").invoke(null);
        Context context = (Context) activityThread.getMethod("getSystemContext").invoke(thread);
        return context.getPackageManager();
    }

    private static String renderPackageIcon(PackageManager packages, String name)
            throws PackageManager.NameNotFoundException {
        try {
            Intent launch = packages.getLaunchIntentForPackage(name);
            ComponentName component = launch == null ? null : launch.getComponent();
            if (component != null && name.equals(component.getPackageName())) {
                ActivityInfo activity = packages.getActivityInfo(component, 0);
                if (activity.icon != 0) {
                    return renderResource(packages, activity.applicationInfo, activity.icon);
                }
            }
        } catch (PackageManager.NameNotFoundException | RuntimeException | LinkageError ignored) {
            // The launcher component may be unavailable or change independently of its package.
        }
        ApplicationInfo app = packages.getApplicationInfo(name, 0);
        if (app.icon == 0) {
            throw new Resources.NotFoundException("No application icon declared");
        }
        return renderResource(packages, app, app.icon);
    }

    @SuppressWarnings("deprecation")
    private static String renderResource(PackageManager packages, ApplicationInfo app, int iconId)
            throws PackageManager.NameNotFoundException {
        // Some OEM loadIcon() implementations consult theme settings through the system
        // context's "android" package, which is not owned by app_process's shell UID.
        // Load the declared resource directly instead of invoking the OEM theme hook.
        return render(packages.getResourcesForApplication(app).getDrawable(iconId));
    }

    private static String render(Drawable icon) {
        // The platform AdaptiveIconDrawable draws its layers and device mask itself. A plain
        // drawable also draws directly; preserve the intrinsic aspect ratio if it has one.
        int width = SIZE;
        int height = SIZE;
        boolean adaptive = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                && icon instanceof AdaptiveIconDrawable;
        if (!adaptive) {
            int w = icon.getIntrinsicWidth();
            int h = icon.getIntrinsicHeight();
            if (w > h && h > 0) {
                height = Math.max(1, (int) Math.round((double) SIZE * h / w));
            } else if (h > w && w > 0) {
                width = Math.max(1, (int) Math.round((double) SIZE * w / h));
            }
        }
        int left = (SIZE - width) / 2;
        int top = (SIZE - height) / 2;
        Bitmap bitmap = Bitmap.createBitmap(SIZE, SIZE, Bitmap.Config.ARGB_8888);
        try {
            icon.setBounds(left, top, left + width, top + height);
            icon.draw(new Canvas(bitmap));
            ByteArrayOutputStream png = new ByteArrayOutputStream();
            if (!bitmap.compress(Bitmap.CompressFormat.PNG, 100, png)) {
                throw new IllegalStateException("PNG encoding failed");
            }
            return Base64.encodeToString(png.toByteArray(), Base64.NO_WRAP);
        } finally {
            bitmap.recycle();
        }
    }
}
