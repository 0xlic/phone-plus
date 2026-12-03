# Android icon reader

Paneo for macOS bundles `android/android-icon-reader.jar`; normal Mac builds do not need Java or an Android SDK. The JAR contains a single DEX entry and runs under `app_process` as adb's shell user. It does not install an APK, launch any requested app, or write icon files on the phone.

The same JAR also provides the menu’s `com.lichen.paneo.LockScreen` entry point. It takes no arguments and asks the Android window manager to lock the phone immediately.

## Rebuild

Use JDK 17 (tested with Temurin 17.0.18+8), Android SDK Platform 34 (revision 3), and Android SDK Build Tools 34.0.0. The build uses the SDK at `ANDROID_SDK_ROOT`, then `ANDROID_HOME`, then `~/Library/Android/sdk` (and `JAVA_HOME` when set).

```sh
android/build.sh         # replace the bundled JAR
android/build.sh --check # rebuild in a temporary directory and compare byte for byte
```

## Wire protocol

On an authorized device or emulator, using the same adb connection as the rest of the app, push the JAR to a unique shell-owned temporary path and invoke it without a PTY. For example, after setting `SERIAL` to your test device:

```sh
remote="/data/local/tmp/paneo-icons-$(uuidgen).jar"
adb -s "$SERIAL" push android/android-icon-reader.jar "$remote"
adb -s "$SERIAL" shell -T "chmod 400 '$remote'"
adb -s "$SERIAL" shell -T \
  "CLASSPATH='$remote' app_process / com.lichen.paneo.IconReader com.android.settings invalid.missing.package android"
adb -s "$SERIAL" shell -T "rm -f '$remote'"
```

- Pass one or more package names. Each is ASCII, at most 255 characters, with dot-separated segments that start with a letter and otherwise contain only letters, digits, and underscores. Single-segment names such as `android` are accepted.
- Each success emits `PACKAGE<TAB>BASE64_PNG` on its own stdout line, in request order. Base64 is standard, padded as needed, and unwrapped. Output is 256×256 with transparency where the drawable leaves space.
- A missing/inaccessible package or rendering error is reported on stderr with no stdout entry; later packages still run. Exit codes: `0` for a completed batch (including partial or no successes), `1` for bootstrap/output failure, `2` for invalid arguments (validated before any output).
- The reader prefers the icon declared by the package's launch activity or alias and falls back to the application's declared icon. It loads these resources directly, avoiding OEM theme hooks that may reject the shell UID (observed on vivo with Android 17). If no usable icon is declared, the package has no stdout entry and the Mac can retain its existing icon or use the Paneo fallback. Android 8+ draws adaptive icons with the platform mask; other drawables keep their intrinsic aspect ratio. The reader does not replicate themed launcher icons or icon packs.
- Built for API 23+. The `app_process` bootstrap reflects into Android's internal `ActivityThread` to obtain a system resource context; it does not elevate the shell UID. Exact visibility follows PackageManager for that shell user (normally user 0); OEMs that block or change the bootstrap may lack icon previews.
