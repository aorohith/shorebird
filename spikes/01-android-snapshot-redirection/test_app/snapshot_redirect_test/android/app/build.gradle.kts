plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.ota.spike.snapshot_redirect_test"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.ota.spike.snapshot_redirect_test"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")

            // Spike-only, and NOT harmless — see the note below before
            // re-enabling it.
            //
            // The intent was to let the device harness use `adb shell run-as`
            // to stage an alternate snapshot into internal storage, on the
            // assumption that this only sets the Android manifest flag and
            // leaves the Flutter build mode alone.
            //
            // That assumption is wrong on Flutter 3.35.4. With this flag on,
            // `flutter build apk --release` produces an APK containing
            // lib/<abi>/libflutter.so and NO libapp.so — there is no AOT
            // snapshot in the APK at all, which is precisely the thing this
            // spike exists to redirect. Verified 2026-08-20 by building the
            // same source with and without the line.
            //
            // tool/build_apks.sh now fails loudly rather than producing an
            // empty artifact, so this cannot silently invalidate a run again.
            // Decide how the harness stages files before turning it back on;
            // options are listed in RUNBOOK.md.
            // isDebuggable = true
        }
    }
}

flutter {
    source = "../.."
}
