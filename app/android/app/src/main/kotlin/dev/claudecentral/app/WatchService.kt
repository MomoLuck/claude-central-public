package dev.claudecentral.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

// --- background watcher: own quiet websocket to central, notifies when a session is done or waits for an answer
class WatchService : Service() {
    companion object {
        private const val CH_ALERT = "alerts"
        private const val CH_WATCH = "watch"
        private const val ONGOING = 1

        fun prefs(c: Context) = c.getSharedPreferences("watch", Context.MODE_PRIVATE)

        // --- the app calls this on every start, only a real change restarts the socket
        fun configure(c: Context, base: String, token: String, pin: String) {
            val p = prefs(c)
            val on = base.isNotEmpty() && token.isNotEmpty()
            val same = p.getBoolean("on", false) == on && p.getString("base", "") == base && p.getString("token", "") == token && p.getString("pin", "") == pin
            if (!same) {
                p.edit().putString("base", base).putString("token", token).putString("pin", pin).putBoolean("on", on).apply()
                c.stopService(Intent(c, WatchService::class.java))
            }
            start(c)
        }

        fun disable(c: Context) {
            prefs(c).edit().putBoolean("on", false).apply()
            c.stopService(Intent(c, WatchService::class.java))
        }

        fun start(c: Context) {
            if (!prefs(c).getBoolean("on", false)) return
            val i = Intent(c, WatchService::class.java)
            try {
                if (Build.VERSION.SDK_INT >= 26) c.startForegroundService(i) else c.startService(i)
            } catch (_: Exception) {
            }
        }

        fun clearAlerts(c: Context) {
            val nm = c.getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            nm.activeNotifications.filter { it.id != ONGOING }.forEach { nm.cancel(it.tag, it.id) }
        }
    }

    private val h = Handler(Looper.getMainLooper())
    private var ws: WebSocket? = null
    private var client: OkHttpClient? = null
    private var backoff = 2000L
    private var dead = false
    private val reconnect = Runnable { connect() }

    // --- network back (wifi, vpn up): don't sit out the backoff
    private val net = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(n: Network) {
            h.post {
                if (ws != null || dead) return@post
                h.removeCallbacks(reconnect)
                backoff = 2000L
                connect()
            }
        }
    }
    private val lastAsks = HashMap<String, Int>()

    override fun onBind(i: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(NotificationChannel(CH_ALERT, "Sessions", NotificationManager.IMPORTANCE_HIGH))
            nm.createNotificationChannel(NotificationChannel(CH_WATCH, "Background connection", NotificationManager.IMPORTANCE_MIN).apply { setShowBadge(false) })
        }
        try {
            (getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager).registerDefaultNetworkCallback(net)
        } catch (_: Exception) {
        }
        val n = ongoing()
        if (Build.VERSION.SDK_INT >= 34) startForeground(ONGOING, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING) else startForeground(ONGOING, n)
    }

    override fun onStartCommand(i: Intent?, flags: Int, id: Int): Int {
        if (!prefs(this).getBoolean("on", false)) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (ws == null) {
            h.removeCallbacks(reconnect)
            connect()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        dead = true
        try {
            (getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager).unregisterNetworkCallback(net)
        } catch (_: Exception) {
        }
        h.removeCallbacksAndMessages(null)
        ws?.cancel()
        client?.let {
            it.dispatcher.executorService.shutdown()
            it.connectionPool.evictAll()
        }
        super.onDestroy()
    }

    private fun builder(ch: String): Notification.Builder =
        if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, ch) else @Suppress("DEPRECATION") Notification.Builder(this)

    private fun open(sid: String?): PendingIntent {
        val i = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        if (sid != null) i.putExtra("sid", sid)
        return PendingIntent.getActivity(this, sid?.hashCode() ?: 0, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    // --- android needs one for the service, so it stays silent, minimal and never changes
    @Suppress("DEPRECATION")
    private fun ongoing(): Notification = builder(CH_WATCH)
        .setSmallIcon(R.drawable.ic_stat)
        .setContentTitle("claude-central")
        .setOngoing(true)
        .setShowWhen(false)
        .setOnlyAlertOnce(true)
        .setPriority(Notification.PRIORITY_MIN)
        .setCategory(Notification.CATEGORY_SERVICE)
        .setContentIntent(open(null))
        .build()

    // --- sid = session id or a page (/apps/<id>); app outages show even with the app open, nothing else would
    private fun show(sid: String, title: String, text: String, slot: Int, always: Boolean) {
        if (MainActivity.visible && !always) return
        val n = builder(CH_ALERT)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setAutoCancel(true)
            .setContentIntent(open(sid))
            .setCategory(Notification.CATEGORY_MESSAGE)
            .build()
        (getSystemService(NOTIFICATION_SERVICE) as NotificationManager).notify(sid, slot, n)
    }

    // --- tls pinned to the fingerprint from pairing, same as the app. no pin = normal cert checks
    private fun http(pin: String): OkHttpClient {
        if (pin.isEmpty()) return OkHttpClient.Builder().pingInterval(30, TimeUnit.SECONDS).connectTimeout(10, TimeUnit.SECONDS).build()
        val tm = object : X509TrustManager {
            override fun checkClientTrusted(c: Array<out X509Certificate>?, a: String?) {}
            override fun checkServerTrusted(c: Array<out X509Certificate>?, a: String?) {
                val fp = MessageDigest.getInstance("SHA-256").digest(c!![0].encoded).joinToString("") { "%02x".format(it) }
                if (fp != pin) throw java.security.cert.CertificateException("pin mismatch")
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
        }
        val ssl = SSLContext.getInstance("TLS").apply { init(null, arrayOf(tm), SecureRandom()) }
        return OkHttpClient.Builder()
            .sslSocketFactory(ssl.socketFactory, tm)
            .hostnameVerifier { _, _ -> true }
            .pingInterval(30, TimeUnit.SECONDS)
            .connectTimeout(10, TimeUnit.SECONDS)
            .build()
    }

    private fun connect() {
        if (dead) return
        val p = prefs(this)
        val base = p.getString("base", "") ?: ""
        val token = p.getString("token", "") ?: ""
        val pin = p.getString("pin", "") ?: ""
        if (base.isEmpty() || token.isEmpty()) return stopSelf()
        val c = client ?: http(pin).also { client = it }
        val url = base.replaceFirst("http", "ws") + "/api/ws?quiet=1"
        ws = c.newWebSocket(Request.Builder().url(url).header("Authorization", "Bearer $token").build(), object : WebSocketListener() {
            override fun onOpen(w: WebSocket, r: Response) {
                h.post { backoff = 2000L }
            }

            override fun onMessage(w: WebSocket, text: String) {
                h.post { handle(text) }
            }

            // central closes (restart, update): answer it, onClosed follows
            override fun onClosing(w: WebSocket, code: Int, reason: String) {
                w.close(1000, null)
            }

            override fun onClosed(w: WebSocket, code: Int, reason: String) = retry(w)
            override fun onFailure(w: WebSocket, t: Throwable, r: Response?) {
                // device removed on central: stop for good, the app pairs again
                if (r?.code == 401) {
                    h.post {
                        prefs(this@WatchService).edit().putBoolean("on", false).apply()
                        stopSelf()
                    }
                    return
                }
                retry(w)
            }
        })
    }

    private fun retry(w: WebSocket) {
        h.post {
            if (w != ws || dead) return@post
            ws = null
            h.postDelayed(reconnect, backoff)
            backoff = (backoff * 2).coerceAtMost(60_000L)
        }
    }

    // --- central decides who gets it (phone or an active pc), we only show what is addressed to us
    private fun handle(text: String) {
        val m = try { JSONObject(text) } catch (_: Exception) { return }
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        when (m.optString("k")) {
            "alert" -> {
                val what = m.optString("what")
                val target = m.optString("open").ifEmpty { m.optString("sid") }
                show(target, m.optString("title").ifEmpty { "session" }, m.optString("text"), if (what == "ask") 3 else 2, what in setOf("down", "up", "fix"))
            }
            "gone" -> lastAsks.remove(m.optString("sid"))
            // questions answered somewhere else: their notification goes away
            "meta" -> {
                val s = m.optJSONObject("s") ?: return
                val id = s.optString("id")
                val n = s.optJSONArray("asks")?.length() ?: 0
                if (n == 0 && (lastAsks.put(id, n) ?: 0) > 0) nm.cancel(id, 3) else lastAsks[id] = n
            }
        }
    }
}
