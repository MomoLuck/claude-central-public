package dev.claudecentral.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

// --- bring the watcher back after reboot or app update
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        if (i.action == Intent.ACTION_BOOT_COMPLETED || i.action == Intent.ACTION_MY_PACKAGE_REPLACED) WatchService.start(c)
    }
}
