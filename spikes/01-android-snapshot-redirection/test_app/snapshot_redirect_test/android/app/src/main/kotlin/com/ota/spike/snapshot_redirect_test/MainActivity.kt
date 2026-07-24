package com.ota.spike.snapshot_redirect_test

import android.os.Bundle
import android.system.Os
import android.util.Log
import io.flutter.embedding.android.FlutterActivity

/**
 * Supplies the OTA spike's alternate snapshot path to native code before the
 * Flutter engine is initialised.
 *
 * [FlutterActivity.onCreate] is what eventually reaches `FlutterLoader
 * .ensureInitializationComplete` -> `FlutterJNI.nativeInit` ->
 * `FlutterMain::Init`, which is where the patched engine reads the override.
 * Setting the variable before `super.onCreate` is therefore the last safe
 * moment to influence `Settings::application_library_path`.
 */
class MainActivity : FlutterActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        applyOtaSnapshotOverride()
        super.onCreate(savedInstanceState)
    }

    private fun applyOtaSnapshotOverride() {
        val path = intent?.getStringExtra(INTENT_EXTRA_KEY)
        if (path.isNullOrEmpty()) {
            Log.i(TAG, "$LOG_PREFIX no $INTENT_EXTRA_KEY extra supplied; using bundled libapp.so")
            return
        }
        try {
            // setenv(3) on the current process. The patched engine reads this
            // with getenv() from FlutterMain::Init.
            Os.setenv(ENV_KEY, path, true)
            Log.i(TAG, "$LOG_PREFIX $ENV_KEY=$path")
        } catch (e: Exception) {
            Log.e(TAG, "$LOG_PREFIX failed to set $ENV_KEY", e)
        }
    }

    private companion object {
        const val TAG = "OtaSpike"
        const val LOG_PREFIX = "OTA_SPIKE_KOTLIN:"
        const val INTENT_EXTRA_KEY = "ota_snapshot_path"
        const val ENV_KEY = "OTA_SNAPSHOT_PATH"
    }
}
