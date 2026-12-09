package dev.claudecentral.app

import android.Manifest
import android.annotation.SuppressLint
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        @Volatile var visible = false
    }

    private var ch: MethodChannel? = null
    private var openSid: String? = null

    // --- app has its own light/dark, so the system must not darken it again
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= 29) window.decorView.isForceDarkAllowed = false
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        openSid = intent?.getStringExtra("sid")
        ch = MethodChannel(engine.dartExecutor.binaryMessenger, "central/native").apply {
            setMethodCallHandler { call, res ->
                when (call.method) {
                    "watch" -> {
                        WatchService.configure(this@MainActivity, call.argument<String>("base") ?: "", call.argument<String>("token") ?: "", call.argument<String>("pin") ?: "")
                        res.success(true)
                    }
                    "unwatch" -> {
                        WatchService.disable(this@MainActivity)
                        res.success(true)
                    }
                    "permit" -> {
                        permit()
                        res.success(true)
                    }
                    "vpn" -> res.success(vpn(call.argument<String>("id") ?: ""))
                    "takeSid" -> {
                        res.success(openSid)
                        openSid = null
                    }
                    "clipHasImage" -> res.success(clip().primaryClipDescription?.hasMimeType("image/*") == true)
                    "clipImage" -> res.success(clipImage())
                    else -> res.notImplemented()
                }
            }
        }
    }

    private fun clip() = getSystemService(CLIPBOARD_SERVICE) as ClipboardManager

    // --- flutter only pastes text, a copied screenshot comes through here
    private fun clipImage(): Map<String, Any>? {
        val uri = clip().primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri ?: return null
        val mime = contentResolver.getType(uri) ?: return null
        if (!mime.startsWith("image/")) return null
        val b = try { contentResolver.openInputStream(uri)?.use { it.readBytes() } } catch (_: Exception) { null } ?: return null
        return mapOf("mime" to mime, "data" to b)
    }

    // --- tap on a notification while the app is alive
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.getStringExtra("sid")?.let { ch?.invokeMethod("open", it) }
    }

    override fun onResume() {
        super.onResume()
        visible = true
        WatchService.clearAlerts(this)
    }

    override fun onPause() {
        visible = false
        super.onPause()
    }

    // --- notification permission (android 13+) and no battery optimisation, so the socket survives doze
    @SuppressLint("BatteryLife")
    private fun permit() {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 7)
            return
        }
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        if (!pm.isIgnoringBatteryOptimizations(packageName)) {
            try {
                startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")))
            } catch (_: Exception) {
            }
        }
    }

    // --- notification answer in: go on with the battery exemption
    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, res: IntArray) {
        super.onRequestPermissionsResult(code, perms, res)
        if (code == 7 && res.firstOrNull() == PackageManager.PERMISSION_GRANTED) permit()
    }

    // --- openvpn connect: start a profile by id (official tasker intent)
    private fun vpn(id: String): Boolean {
        if (id.isBlank()) return false
        val i = Intent("net.openvpn.openvpn.CONNECT").apply {
            component = ComponentName("net.openvpn.openvpn", "net.openvpn.unified.MainActivity")
            putExtra("net.openvpn.openvpn.AUTOSTART_PROFILE_ID", id.trim())
            putExtra("net.openvpn.openvpn.AUTOCONNECT", true)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            startActivity(i)
            true
        } catch (_: Exception) {
            false
        }
    }
}
