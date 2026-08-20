package com.ota.spike.snapshot_redirect_test

import android.content.Context
import android.os.Bundle
import android.system.Os
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import java.io.File

/**
 * Points the Flutter engine at an alternate `libapp.so` before the Dart VM
 * resolves its AOT snapshot.
 *
 * Two delivery mechanisms are supported, selected by the `ota_mode` intent
 * extra, because they reach the same engine state by different routes:
 *
 * * `shellarg` (default) — works on a **stock** engine. An extra
 *   `--aot-shared-library-name=<path>` is passed as a Dart VM arg.
 *   `FlutterLoader.ensureInitializationComplete` splices caller-supplied args
 *   into `shellArgs` *before* appending its own two
 *   `--aot-shared-library-name` entries, so ours lands first in
 *   `Settings::application_library_path`. `SearchMapping` in
 *   `runtime/dart_snapshot.cc` walks that vector in order and takes the first
 *   library whose snapshot symbols resolve, so the alternate library wins.
 *   These are *prepend* semantics, matching Shorebird's iOS/interpreter
 *   branch, and they fail soft: a bad path silently falls back to the bundled
 *   snapshot.
 *
 * * `env` — requires the patched engine in `engine-patch/`. The path is
 *   published with `setenv(3)` and the engine hook clears and replaces
 *   `application_library_path`, matching Shorebird's Android branch. Strictly
 *   stronger, and fails hard: no bundled snapshot is left to fall back to.
 *
 * `both` sets both. On a patched engine the clear-and-replace wins and targets
 * the same file, so the outcome is identical.
 *
 * Ordering note: [FlutterActivity.onCreate] is what eventually reaches
 * `FlutterLoader.ensureInitializationComplete` -> `FlutterJNI.nativeInit` ->
 * `FlutterMain::Init`. Publishing the env var before `super.onCreate` and
 * supplying VM args from [provideFlutterEngine] both land inside that window.
 */
class MainActivity : FlutterActivity() {

    private var otaPath: String? = null
    private var otaMode: String = MODE_SHELL_ARG

    override fun onCreate(savedInstanceState: Bundle?) {
        otaMode = intent?.getStringExtra(EXTRA_MODE)?.takeIf { it.isNotEmpty() } ?: MODE_SHELL_ARG
        // Staging exists because `adb` cannot write into a non-debuggable app's
        // internal storage, but the snapshot has to be dlopen()ed from there.
        otaPath = stageFromExternal()
            ?: intent?.getStringExtra(EXTRA_PATH)?.takeIf { it.isNotEmpty() }

        Log.i(TAG, "$PREFIX filesDir=${filesDir.absolutePath}")
        val path = otaPath
        if (path == null) {
            Log.i(TAG, "$PREFIX no override supplied; booting the bundled libapp.so")
        } else {
            Log.i(TAG, "$PREFIX mode=$otaMode path=$path exists=${File(path).isFile}")
            if (otaMode == MODE_ENV || otaMode == MODE_BOTH) {
                publishEnvVar(path)
            }
        }
        super.onCreate(savedInstanceState)
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        val path = otaPath
        if (path == null || (otaMode != MODE_SHELL_ARG && otaMode != MODE_BOTH)) {
            return super.provideFlutterEngine(context)
        }
        val args = arrayOf("--$AOT_SHARED_LIBRARY_NAME=$path")
        Log.i(TAG, "$PREFIX creating FlutterEngine with dartVmArgs=${args.joinToString(" ")}")
        return FlutterEngine(context, args)
    }

    /**
     * Copies a snapshot the harness dropped in this app's external files dir
     * into internal storage, and returns the internal path. Internal storage is
     * labelled `app_data_file` and is not mounted `noexec`, so it is the only
     * adb-reachable location a snapshot can actually be `dlopen`ed from.
     */
    private fun stageFromExternal(): String? {
        val from = intent?.getStringExtra(EXTRA_STAGE_FROM)?.takeIf { it.isNotEmpty() }
            ?: return null
        val src = File(from)
        if (!src.isFile) {
            Log.e(TAG, "$PREFIX stage source '$from' is not a readable file")
            return null
        }
        return try {
            val dst = File(filesDir, src.name)
            src.copyTo(dst, overwrite = true)
            dst.setReadable(true, true)
            Log.i(TAG, "$PREFIX staged $from -> ${dst.absolutePath} (${dst.length()} bytes)")
            dst.absolutePath
        } catch (e: Exception) {
            Log.e(TAG, "$PREFIX failed to stage $from", e)
            null
        }
    }

    private fun publishEnvVar(path: String) {
        try {
            Os.setenv(ENV_KEY, path, true)
            Log.i(TAG, "$PREFIX setenv $ENV_KEY=$path")
        } catch (e: Exception) {
            Log.e(TAG, "$PREFIX failed to set $ENV_KEY", e)
        }
    }

    private companion object {
        const val TAG = "OtaSpike"
        const val PREFIX = "OTA_SPIKE_KOTLIN:"
        const val EXTRA_PATH = "ota_snapshot_path"
        const val EXTRA_STAGE_FROM = "ota_stage_from"
        const val EXTRA_MODE = "ota_mode"
        const val MODE_SHELL_ARG = "shellarg"
        const val MODE_ENV = "env"
        const val MODE_BOTH = "both"
        const val ENV_KEY = "OTA_SNAPSHOT_PATH"
        const val AOT_SHARED_LIBRARY_NAME = "aot-shared-library-name"
    }
}
