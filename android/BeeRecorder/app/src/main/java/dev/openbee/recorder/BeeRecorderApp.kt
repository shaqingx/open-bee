package dev.openbee.recorder

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context

class BeeRecorderApp : Application() {
    override fun onCreate() {
        super.onCreate()
        createNotificationChannels()
    }

    private fun createNotificationChannels() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val serviceChannel = NotificationChannel(
            CHANNEL_SERVICE,
            "Bee 后台录音服务",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "保持与 Bee Frontier 的后台低功耗蓝牙连接"
            setShowBadge(false)
        }
        val alertChannel = NotificationChannel(
            CHANNEL_ALERTS,
            "断连提醒",
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "当 Bee Frontier 长时间断开连接时提醒"
        }
        val meetingChannel = NotificationChannel(
            CHANNEL_MEETING,
            "会议状态回执",
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "通过 Bee 机身按键开始或结束会议时的即时状态通知"
        }
        nm.createNotificationChannel(serviceChannel)
        nm.createNotificationChannel(alertChannel)
        nm.createNotificationChannel(meetingChannel)
    }

    companion object {
        const val CHANNEL_SERVICE = "bee_ble_service"
        const val CHANNEL_ALERTS = "bee_disconnect_alerts"
        const val CHANNEL_MEETING = "bee_meeting_receipts"
    }
}
