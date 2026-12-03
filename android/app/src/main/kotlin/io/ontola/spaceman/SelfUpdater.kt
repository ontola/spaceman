package io.ontola.spaceman

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/// Installs an update APK that Dart downloaded and checked, through the
/// system's PackageInstaller. Android only accepts it when it is signed with
/// the same key as the installed app. The first time Android asks the user
/// to confirm; once SpaceMan installed itself, Android 12+ updates it
/// without asking.
class SelfUpdater(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "spaceman/update")

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, -999)) {
                PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                    val confirm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(Intent.EXTRA_INTENT)
                    }
                    confirm?.let {
                        it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        activity.startActivity(it)
                    }
                }
                PackageInstaller.STATUS_SUCCESS ->
                    channel.invokeMethod("installResult", mapOf("ok" to true))
                else -> channel.invokeMethod(
                    "installResult",
                    mapOf(
                        "ok" to false,
                        "status" to status,
                        "message" to intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE),
                    ),
                )
            }
        }
    }

    init {
        val filter = IntentFilter(ACTION)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            activity.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            activity.registerReceiver(receiver, filter)
        }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "install" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !activity.packageManager.canRequestPackageInstalls()
                    ) {
                        activity.startActivity(
                            Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:${activity.packageName}"),
                            ),
                        )
                        result.success("needsPermission")
                        return@setMethodCallHandler
                    }
                    val path = call.argument<String>("path")!!
                    Thread {
                        try {
                            install(File(path))
                            activity.runOnUiThread { result.success("started") }
                        } catch (e: Exception) {
                            activity.runOnUiThread { result.error("install", e.message, null) }
                        }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }

    fun dispose() {
        try {
            activity.unregisterReceiver(receiver)
        } catch (e: IllegalArgumentException) {
            // Not registered.
        }
    }

    private fun install(apk: File) {
        val installer = activity.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(activity.packageName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }
        val id = installer.createSession(params)
        installer.openSession(id).use { session ->
            apk.inputStream().use { input ->
                session.openWrite("SpaceMan.apk", 0, apk.length()).use { out ->
                    input.copyTo(out)
                    session.fsync(out)
                }
            }
            // The installer fills in the status, so the intent must be mutable.
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
            val pending = PendingIntent.getBroadcast(
                activity,
                id,
                Intent(ACTION).setPackage(activity.packageName),
                flags,
            )
            session.commit(pending.intentSender)
        }
    }

    companion object {
        private const val ACTION = "io.ontola.spaceman.UPDATE_STATUS"
    }
}
