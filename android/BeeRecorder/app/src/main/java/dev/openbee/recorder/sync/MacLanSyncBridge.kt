package dev.openbee.recorder.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import dev.openbee.recorder.audio.RecordedSegment
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

sealed class MacSyncStatus {
    data object Searching : MacSyncStatus()
    data class Online(val host: String, val lastSyncedAtMs: Long?) : MacSyncStatus()
    data class Syncing(val host: String, val completed: Int, val total: Int) : MacSyncStatus()
    data class Offline(val reason: String) : MacSyncStatus()

    val isOnlineOrSyncing: Boolean get() = this is Online || this is Syncing
    val isSyncingNow: Boolean get() = this is Syncing

    val summaryText: String
        get() = when (this) {
            is Searching -> "等待发现 Mac"
            is Online -> {
                val timePart = lastSyncedAtMs?.let {
                    " · ${SimpleDateFormat("HH:mm", Locale.US).format(Date(it))}"
                } ?: ""
                "$host$timePart"
            }
            is Syncing -> if (total > 0) "同步中 $completed/$total" else "核对中…"
            is Offline -> reason
        }
}

data class MacManualSyncFeedback(
    val id: Long = System.nanoTime(),
    val text: String,
    val didUpload: Boolean,
    val isFailure: Boolean = false,
    val isMinutesTrigger: Boolean = false
)

/**
 * Zero-config LAN + Tailscale sync bridge matching iOS `MacLanSyncBridge.swift`:
 * - Discovers Mac's `_beerecorder._tcp` via Android `NsdManager` (Bonjour/mDNS).
 * - Falls back to optional manual host (e.g., Tailscale IP:18820).
 * - Exact auth token: `SHA256("<aes_ctr_key_hex_lowercase>:bee-lan-sync-v1")` in `X-Bee-Token`.
 * - Endpoints: GET /v1/manifest, PUT /v1/file/<date>/<name>, PUT /v1/bookmarks, PUT /v1/meetings, POST /v1/trigger.
 */
class MacLanSyncBridge(
    private val context: Context,
    aesCtrKeyHex: String?,
    initialManualHost: String = ""
) {
    private data class TargetMac(val displayName: String, val baseUrl: String)
    private data class ManifestResp(
        val files: Map<String, Long>,
        val bookmarksSha1: String,
        val meetingsSha1: String
    )

    @Volatile private var authToken: String? = deriveAuthToken(aesCtrKeyHex)
    private val executor = Executors.newSingleThreadExecutor { r -> Thread(r, "bee-mac-sync") }
    private val isSyncing = AtomicBoolean(false)

    @Volatile private var discoveredMac: TargetMac? = null
    @Volatile private var manualHostString: String = initialManualHost.trim()
    @Volatile private var lastSyncedAtMs: Long? = null
    @Volatile private var lastAutoSyncAtMs: Long = 0L

    private var nsdManager: NsdManager? = null
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null

    var onStatusChange: ((MacSyncStatus) -> Unit)? = null
    var onManualFeedback: ((MacManualSyncFeedback) -> Unit)? = null
    var onLog: ((String, String) -> Unit)? = null
    var onMacDiscovered: (() -> Unit)? = null

    private val prefs = context.getSharedPreferences("bee_sync_prefs", Context.MODE_PRIVATE)

    init {
        val saved = prefs.getLong("last_synced_at_ms", 0L)
        if (saved > 0L) lastSyncedAtMs = saved
    }

    fun startDiscovery() {
        stopDiscovery()
        try {
            val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            multicastLock = wifi?.createMulticastLock("bee_nsd_lock")?.apply {
                setReferenceCounted(true)
                acquire()
            }
        } catch (_: Exception) {}

        val mgr = context.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        nsdManager = mgr
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) {}
            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (!serviceInfo.serviceType.contains("_beerecorder")) return
                try {
                    @Suppress("DEPRECATION")
                    mgr.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                        override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {}
                        override fun onServiceResolved(resolved: NsdServiceInfo) {
                            @Suppress("DEPRECATION")
                            val hostAddr = resolved.host?.hostAddress ?: return
                            val port = if (resolved.port > 0) resolved.port else DEFAULT_PORT
                            val name = resolved.serviceName.ifBlank { hostAddr }
                            val target = TargetMac(name, "http://$hostAddr:$port")
                            val changed = discoveredMac != target
                            discoveredMac = target
                            onStatusChange?.invoke(MacSyncStatus.Online(name, lastSyncedAtMs))
                            if (changed) {
                                onLog?.invoke("SYNC", "局域网发现 Mac：$name ($hostAddr:$port)")
                                onMacDiscovered?.invoke()
                            }
                        }
                    })
                } catch (_: Exception) {}
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                if (discoveredMac?.displayName == serviceInfo.serviceName) {
                    discoveredMac = null
                    val fallback = parseManualEndpoint(manualHostString)
                    if (fallback != null) {
                        onStatusChange?.invoke(MacSyncStatus.Online(fallback.displayName, lastSyncedAtMs))
                    } else {
                        onStatusChange?.invoke(MacSyncStatus.Searching)
                    }
                }
            }

            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                onLog?.invoke("SYNC", "mDNS 扫描启动失败 (code=$errorCode)")
            }

            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
        }
        discoveryListener = listener
        try {
            mgr.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            onLog?.invoke("SYNC", "mDNS 发现异常：${e.localizedMessage}")
        }
    }

    fun stopDiscovery() {
        try {
            discoveryListener?.let { nsdManager?.stopServiceDiscovery(it) }
        } catch (_: Exception) {}
        discoveryListener = null
        try {
            if (multicastLock?.isHeld == true) multicastLock?.release()
        } catch (_: Exception) {}
        multicastLock = null
    }

    fun updateAuthKey(aesCtrKeyHex: String?) {
        authToken = deriveAuthToken(aesCtrKeyHex)
    }

    fun setManualHost(raw: String) {
        manualHostString = raw.trim()
        if (discoveredMac == null) {
            val target = parseManualEndpoint(manualHostString)
            if (target != null) {
                onStatusChange?.invoke(MacSyncStatus.Online(target.displayName, lastSyncedAtMs))
            } else {
                onStatusChange?.invoke(MacSyncStatus.Searching)
            }
        }
    }

    fun syncNow(
        segments: List<RecordedSegment>,
        excludingActiveFileName: String?,
        bookmarksFile: File,
        meetingsFile: File,
        reason: String,
        isManual: Boolean
    ) {
        val token = authToken ?: run {
            if (isManual) onManualFeedback?.invoke(MacManualSyncFeedback(text = "缺少密钥", didUpload = false, isFailure = true))
            return
        }
        val now = System.currentTimeMillis()
        if (!isManual && (now - lastAutoSyncAtMs) < 5_000L) return
        if (!isSyncing.compareAndSet(false, true)) return
        if (!isManual) lastAutoSyncAtMs = now

        executor.execute {
            try {
                val target = resolveReachableTarget(token, isManual)
                if (target == null) {
                    onStatusChange?.invoke(MacSyncStatus.Offline("未连接到 Mac"))
                    if (isManual) {
                        onManualFeedback?.invoke(MacManualSyncFeedback(text = "Mac 不在线", didUpload = false, isFailure = true))
                    }
                    return@execute
                }

                onStatusChange?.invoke(MacSyncStatus.Syncing(target.displayName, 0, 0))
                val manifest = fetchManifest(target.baseUrl, token)
                if (manifest == null) {
                    onStatusChange?.invoke(MacSyncStatus.Offline("连接 Mac 超时"))
                    if (isManual) {
                        onManualFeedback?.invoke(MacManualSyncFeedback(text = "连接失败", didUpload = false, isFailure = true))
                    }
                    return@execute
                }

                val pending = segments.filter { seg ->
                    if (seg.fileName == excludingActiveFileName) return@filter false
                    if (!seg.file.exists() || seg.fileSizeBytes <= 0L) return@filter false
                    val remoteSize = manifest.files["${seg.dateFolder}/${seg.fileName}"]
                    remoteSize == null || remoteSize != seg.fileSizeBytes
                }.sortedBy { it.createdAtMs }

                var uploadedFiles = 0
                val total = pending.size
                for ((idx, seg) in pending.withIndex()) {
                    onStatusChange?.invoke(MacSyncStatus.Syncing(target.displayName, idx, total))
                    if (uploadSegment(target.baseUrl, token, seg)) {
                        uploadedFiles++
                    }
                }

                var metaUpdated = false
                if (bookmarksFile.exists()) {
                    val bmBytes = bookmarksFile.readBytes()
                    if (bmBytes.isNotEmpty()) {
                        val bmSha = sha1Hex(bmBytes)
                        val lastBmSha = prefs.getString("last_uploaded_bookmarks_sha1", "") ?: ""
                        val shouldPushBm = manifest.bookmarksSha1.isEmpty() || (bmSha != manifest.bookmarksSha1 && bmSha != lastBmSha)
                        if (shouldPushBm && uploadMeta(target.baseUrl, "v1/bookmarks", token, bmBytes)) {
                            metaUpdated = true
                            prefs.edit().putString("last_uploaded_bookmarks_sha1", bmSha).apply()
                        }
                    }
                }
                if (meetingsFile.exists()) {
                    val mtBytes = meetingsFile.readBytes()
                    if (mtBytes.isNotEmpty()) {
                        val mtSha = sha1Hex(mtBytes)
                        val lastMtSha = prefs.getString("last_uploaded_meetings_sha1", "") ?: ""
                        val shouldPushMt = manifest.meetingsSha1.isEmpty() || (mtSha != manifest.meetingsSha1 && mtSha != lastMtSha)
                        if (shouldPushMt && uploadMeta(target.baseUrl, "v1/meetings", token, mtBytes)) {
                            metaUpdated = true
                            prefs.edit().putString("last_uploaded_meetings_sha1", mtSha).apply()
                        }
                    }
                }

                val doneMs = System.currentTimeMillis()
                lastSyncedAtMs = doneMs
                prefs.edit().putLong("last_synced_at_ms", doneMs).apply()
                onStatusChange?.invoke(MacSyncStatus.Online(target.displayName, doneMs))

                if (uploadedFiles > 0 || metaUpdated) {
                    onLog?.invoke("SYNC", "同步至 ${target.displayName} 完成（$reason）：上传 $uploadedFiles 段" + if (metaUpdated) " + 标记" else "")
                }
                if (isManual) {
                    val msg = when {
                        uploadedFiles > 0 -> "已上传 $uploadedFiles 段"
                        metaUpdated -> "已同步标记"
                        else -> "已是最新"
                    }
                    onManualFeedback?.invoke(MacManualSyncFeedback(text = msg, didUpload = uploadedFiles > 0 || metaUpdated))
                }
            } finally {
                isSyncing.set(false)
            }
        }
    }

    fun triggerMinutesNow() {
        val token = authToken ?: return
        if (!isSyncing.compareAndSet(false, true)) return
        executor.execute {
            try {
                val target = resolveReachableTarget(token, isManual = true)
                if (target == null) {
                    onStatusChange?.invoke(MacSyncStatus.Offline("未连接到 Mac"))
                    onManualFeedback?.invoke(MacManualSyncFeedback(text = "Mac 不在线", didUpload = false, isFailure = true, isMinutesTrigger = true))
                    return@execute
                }
                onStatusChange?.invoke(MacSyncStatus.Syncing(target.displayName, 0, 0))
                val resp = postTrigger(target.baseUrl, token)
                if (resp != null) {
                    onStatusChange?.invoke(MacSyncStatus.Online(target.displayName, lastSyncedAtMs))
                    val (days, sessions) = resp
                    val msg = if (sessions > 0) "已触发 $sessions 场" else "均已是最新"
                    onLog?.invoke("SYNC", if (sessions > 0) "已触发 ${target.displayName} 生成纪要（$days 天 · $sessions 场）" else "已核对 ${target.displayName}，所有纪要已是最新")
                    onManualFeedback?.invoke(MacManualSyncFeedback(text = msg, didUpload = sessions > 0, isMinutesTrigger = true))
                } else {
                    onStatusChange?.invoke(MacSyncStatus.Offline("触发纪要失败"))
                    onManualFeedback?.invoke(MacManualSyncFeedback(text = "触发失败", didUpload = false, isFailure = true, isMinutesTrigger = true))
                }
            } finally {
                isSyncing.set(false)
            }
        }
    }

    private fun resolveReachableTarget(token: String, isManual: Boolean): TargetMac? {
        val candidates = ArrayList<TargetMac>(2)
        discoveredMac?.let { candidates.add(it) }
        parseManualEndpoint(manualHostString)?.let { manual ->
            if (candidates.none { it.baseUrl == manual.baseUrl }) candidates.add(manual)
        }
        if (candidates.isEmpty()) return null
        if (candidates.size == 1) return candidates[0]
        for (c in candidates) {
            if (fetchManifest(c.baseUrl, token, timeoutMs = if (isManual) 3500 else 2500) != null) {
                return c
            }
        }
        return candidates.first()
    }

    private fun parseManualEndpoint(raw: String): TargetMac? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        var normalized = trimmed
        if (!normalized.startsWith("http://") && !normalized.startsWith("https://")) {
            normalized = "http://$normalized"
        }
        return try {
            val u = URL(normalized)
            val port = if (u.port > 0) u.port else DEFAULT_PORT
            val base = "${u.protocol}://${u.host}:$port"
            TargetMac(u.host, base)
        } catch (_: Exception) {
            null
        }
    }

    private fun fetchManifest(baseUrl: String, token: String, timeoutMs: Int = 5000): ManifestResp? {
        return try {
            val conn = (URL("$baseUrl/v1/manifest").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                setRequestProperty("X-Bee-Token", token)
            }
            if (conn.responseCode != 200) return null
            val body = conn.inputStream.bufferedReader().use { it.readText() }
            val obj = JSONObject(body)
            val filesObj = obj.optJSONObject("files") ?: JSONObject()
            val filesMap = HashMap<String, Long>()
            val keys = filesObj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                filesMap[k] = filesObj.optLong(k, -1L)
            }
            ManifestResp(
                files = filesMap,
                bookmarksSha1 = obj.optString("bookmarks_sha1", ""),
                meetingsSha1 = obj.optString("meetings_sha1", "")
            )
        } catch (_: Exception) {
            null
        }
    }

    private fun uploadSegment(baseUrl: String, token: String, segment: RecordedSegment): Boolean {
        return try {
            val data = segment.file.readBytes()
            val conn = (URL("$baseUrl/v1/file/${segment.dateFolder}/${segment.fileName}").openConnection() as HttpURLConnection).apply {
                requestMethod = "PUT"
                doOutput = true
                connectTimeout = 10_000
                readTimeout = 25_000
                setRequestProperty("X-Bee-Token", token)
                setRequestProperty("Content-Type", "audio/aac")
                setFixedLengthStreamingMode(data.size)
            }
            conn.outputStream.use { it.write(data) }
            conn.responseCode == 200
        } catch (_: Exception) {
            false
        }
    }

    private fun uploadMeta(baseUrl: String, path: String, token: String, data: ByteArray): Boolean {
        return try {
            val conn = (URL("$baseUrl/$path").openConnection() as HttpURLConnection).apply {
                requestMethod = "PUT"
                doOutput = true
                connectTimeout = 8_000
                readTimeout = 12_000
                setRequestProperty("X-Bee-Token", token)
                setRequestProperty("Content-Type", "application/x-ndjson; charset=utf-8")
                setFixedLengthStreamingMode(data.size)
            }
            conn.outputStream.use { it.write(data) }
            conn.responseCode == 200
        } catch (_: Exception) {
            false
        }
    }

    private fun postTrigger(baseUrl: String, token: String): Pair<Int, Int>? {
        return try {
            val body = "{}".toByteArray(Charsets.UTF_8)
            val conn = (URL("$baseUrl/v1/trigger").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                doOutput = true
                connectTimeout = 8_000
                readTimeout = 12_000
                setRequestProperty("X-Bee-Token", token)
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
                setFixedLengthStreamingMode(body.size)
            }
            conn.outputStream.use { it.write(body) }
            if (conn.responseCode != 200) return null
            val text = conn.inputStream.bufferedReader().use { it.readText() }
            val obj = JSONObject(text)
            val days = obj.optJSONArray("pending_dates")?.length() ?: 0
            val sessions = obj.optInt("pending_sessions", 0)
            days to sessions
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        const val SERVICE_TYPE = "_beerecorder._tcp."
        const val DEFAULT_PORT = 18820

        fun deriveAuthToken(aesCtrKeyHex: String?): String? {
            val raw = aesCtrKeyHex?.trim()?.lowercase(Locale.US) ?: return null
            if (raw.length != 32) return null
            val digest = MessageDigest.getInstance("SHA-256").digest("$raw:bee-lan-sync-v1".toByteArray(Charsets.UTF_8))
            return digest.joinToString("") { "%02x".format(it.toInt() and 0xFF) }
        }

        private fun sha1Hex(data: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-1").digest(data)
            return digest.joinToString("") { "%02x".format(it.toInt() and 0xFF) }
        }
    }
}
