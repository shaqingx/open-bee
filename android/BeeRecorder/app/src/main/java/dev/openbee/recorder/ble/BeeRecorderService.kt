package dev.openbee.recorder.ble

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import dev.openbee.recorder.BeeRecorderApp
import dev.openbee.recorder.MainActivity

/**
 * Persistent foreground service keeping BLE connection & background AAC capture alive
 * Keeps BLE connection and audio recording alive reliably on Android (`connectedDevice` foreground service type).
 */
class BeeRecorderService : Service() {

    private lateinit var ble: BeeBLEManager

    override fun onCreate() {
        super.onCreate()
        ble = BeeBLEManager.getInstance(applicationContext)
        ble.onServiceNotificationUpdate = { updateNotification() }
        startForegroundCompat()
        ble.startIfBonded()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundCompat()
        ble.startIfBonded()
        return START_STICKY
    }

    override fun onDestroy() {
        ble.onServiceNotificationUpdate = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun startForegroundCompat() {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                startForeground(
                    NOTIF_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
                )
            } catch (_: Exception) {
                startForeground(NOTIF_ID, notification)
            }
        } else {
            startForeground(NOTIF_ID, notification)
        }
    }

    private fun updateNotification() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        nm.notify(NOTIF_ID, buildNotification())
    }

    private fun buildNotification(): Notification {
        val st = ble.uiState.value
        val statusText = when {
            st.isRecordingVoiceMemo -> "正在录语音备忘"
            st.phase == ConnectionPhase.STREAMING -> "后台录音中"
            st.phase == ConnectionPhase.CONNECTED_MUTED -> "硬件已静音待命"
            st.phase == ConnectionPhase.WAITING_RECONNECT -> "等待 Bee 靠近自动重连"
            st.phase == ConnectionPhase.CONNECTING || st.phase == ConnectionPhase.HANDSHAKING -> "正在连接 Bee…"
            st.phase == ConnectionPhase.SCANNING -> "正在搜索 Bee…"
            st.phase == ConnectionPhase.BLUETOOTH_UNAVAILABLE -> "蓝牙未开启"
            else -> "等待绑定 Bee Frontier"
        }
        val batText = st.batteryPercent?.let { " · $it%" + if (st.isCharging) " 充电中" else "" } ?: ""
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, BeeRecorderApp.CHANNEL_SERVICE)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Bee$batText")
            .setContentText(statusText)
            .setContentIntent(pi)
            .setOngoing(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    companion object {
        private const val NOTIF_ID = 1001

        fun start(context: Context) {
            val intent = Intent(context, BeeRecorderService::class.java)
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (_: Exception) {}
        }
    }
}

class BeeBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            val prefs = context.getSharedPreferences("bee_recorder_prefs", Context.MODE_PRIVATE)
            if (prefs.getBoolean("bee.autoReconnect", true) && prefs.getString("bee.deviceAddress", null) != null) {
                val hasPerm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    ContextCompat.checkSelfPermission(context, android.Manifest.permission.BLUETOOTH_CONNECT) ==
                        android.content.pm.PackageManager.PERMISSION_GRANTED
                } else true
                if (hasPerm) {
                    BeeRecorderService.start(context)
                }
            }
        }
    }
}
