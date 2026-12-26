package dev.openbee.recorder.ble

import android.annotation.SuppressLint
import android.app.NotificationManager
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import androidx.core.app.NotificationCompat
import dev.openbee.recorder.BeeRecorderApp
import dev.openbee.recorder.audio.ActiveMeetingDraft
import dev.openbee.recorder.audio.AdtsDurationCalculator
import dev.openbee.recorder.audio.AdtsFrameDecoder
import dev.openbee.recorder.audio.AdtsReassembler
import dev.openbee.recorder.audio.AudioWaveformCache
import dev.openbee.recorder.audio.BeeAudioDecryptor
import dev.openbee.recorder.audio.BeeBookmark
import dev.openbee.recorder.audio.BeeMeeting
import dev.openbee.recorder.audio.BeeMeetingSegment
import dev.openbee.recorder.audio.BookmarkStore
import dev.openbee.recorder.audio.MeetingStore
import dev.openbee.recorder.audio.RecordedSegment
import dev.openbee.recorder.audio.RecordingSegmentWriter
import dev.openbee.recorder.audio.SegmentSealReason
import dev.openbee.recorder.audio.SpeechVADEngine
import dev.openbee.recorder.audio.TrashedSegment
import dev.openbee.recorder.protocol.BeeProtocol
import dev.openbee.recorder.protocol.BeeSecrets
import dev.openbee.recorder.protocol.hexToByteArray
import dev.openbee.recorder.protocol.toHexString
import dev.openbee.recorder.sync.MacLanSyncBridge
import dev.openbee.recorder.sync.MacManualSyncFeedback
import dev.openbee.recorder.sync.MacSyncStatus
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import java.io.File
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min

enum class ConnectionPhase {
    IDLE,
    BLUETOOTH_UNAVAILABLE,
    SCANNING,
    WAITING_RECONNECT,
    CONNECTING,
    HANDSHAKING,
    STREAMING,
    CONNECTED_MUTED
}

enum class BeeButtonAction(val rawValue: String, val title: String) {
    VOICE_MEMO("voice_memo", "语音备忘（长按留一段话）"),
    TOGGLE_MEETING("toggle_meeting", "开始 / 结束会议"),
    MARK_HIGHLIGHT("mark_highlight", "标重点（打时间戳不切文件）"),
    SPLIT_SEGMENT("split_segment", "切段保存"),
    TOGGLE_MUTE("toggle_mute", "开始 / 停止录音"),
    NONE("none", "无动作");

    companion object {
        val doublePressOptions = listOf(MARK_HIGHLIGHT, TOGGLE_MEETING, SPLIT_SEGMENT, TOGGLE_MUTE, NONE)
        val holdOptions = listOf(VOICE_MEMO, TOGGLE_MEETING, MARK_HIGHLIGHT, SPLIT_SEGMENT, TOGGLE_MUTE, NONE)
        fun fromRaw(raw: String?, default: BeeButtonAction): BeeButtonAction {
            if (raw == "split_and_star" || raw == "bookmark") return MARK_HIGHLIGHT
            return entries.firstOrNull { it.rawValue == raw } ?: default
        }
    }
}

data class LogEntry(
    val id: Long = System.nanoTime(),
    val timestampMs: Long = System.currentTimeMillis(),
    val level: String,
    val message: String
) {
    val formattedTime: String get() = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date(timestampMs))
}

data class SegmentBookmarkMarker(
    val id: Long,
    val offsetSeconds: Double,
    val wallClockText: String
)

data class BeeTelemetryState(
    val totalPackets: Int = 0,
    val totalFrames: Int = 0,
    val totalBytes: Long = 0L,
    val currentSegmentFrames: Int = 0,
    val currentSegmentBytes: Long = 0L,
    val decryptErrors: Int = 0,
    val sampleRate: Int = 16000,
    val activeSegmentName: String = "等待语音帧",
    val isVoiceGateStandby: Boolean = false,
    val silenceElapsedSeconds: Int = 0,
    val silenceThresholdSeconds: Int = 45,
    val isNeuralVadLoaded: Boolean = false,
    val liveWaveformBars: List<Float> = emptyList()
) {
    val estimatedAudioDurationText: String
        get() = AdtsDurationCalculator.formatTime((totalFrames * 1024.0) / max(sampleRate, 1))

    val currentSegmentDurationText: String
        get() = AdtsDurationCalculator.formatTime((currentSegmentFrames * 1024.0) / max(sampleRate, 1))

    val currentSegmentSizeText: String
        get() = AdtsDurationCalculator.formatSize(currentSegmentBytes)
}

data class BeeUiState(
    val phase: ConnectionPhase = ConnectionPhase.IDLE,
    val deviceStateText: String = "—",
    val deviceIdText: String = "—",
    val desiredRecording: Boolean = true,
    val autoReconnect: Boolean = true,
    val isScanning: Boolean = false,
    val hasBondedDevice: Boolean = false,
    val secretsLoaded: Boolean = false,
    val isRecordingVoiceMemo: Boolean = false,
    val batteryPercent: Int? = null,
    val batteryMillivolts: Int? = null,
    val isCharging: Boolean = false,
    val ledBrightness: Int? = null,
    val audioBitrate: Int? = null,
    val singlePressMuteEnabled: Boolean = true,
    val doublePressAction: BeeButtonAction = BeeButtonAction.MARK_HIGHLIGHT,
    val holdAction: BeeButtonAction = BeeButtonAction.VOICE_MEMO,
    val silenceSealSeconds: Int = 45,
    val disconnectAlertMinutes: Int = 3,
    val recordScheduleEnabled: Boolean = false,
    val recordScheduleStartMinute: Int = 9 * 60,
    val recordScheduleEndMinute: Int = 23 * 60,
    val recordScheduleWeekdays: Set<Int> = setOf(1, 2, 3, 4, 5, 6, 7),
    val isInNightSleep: Boolean = false,
    val disconnectCount: Int = 0,
    val watchdogRecoveryCount: Int = 0,
    val todayBookmarkCount: Int = 0,
    val bookmarks: List<BeeBookmark> = emptyList(),
    val activeMeeting: ActiveMeetingDraft? = null,
    val meetings: List<BeeMeeting> = emptyList(),
    val macSyncStatus: MacSyncStatus = MacSyncStatus.Searching,
    val macManualHost: String = "",
    val macManualSyncFeedback: MacManualSyncFeedback? = null,
    val activeRecordingFileName: String? = null,
    val segments: List<RecordedSegment> = emptyList(),
    val trashedSegments: List<TrashedSegment> = emptyList()
) {
    val isMeetingActivelyRecording: Boolean get() = activeMeeting?.isActivelyRecording == true
}

@SuppressLint("MissingPermission")
class BeeBLEManager private constructor(private val appContext: Context) {

    private enum class HandshakeStep {
        NONE,
        WAITING_CONTROL_CCCD,
        WAITING_ENCRYPTION_KEY_ACK,
        WAITING_SESSION_NONCE,
        WAITING_INITIAL_STATE,
        WAITING_RECORDING_STATE_CONFIRM,
        READY
    }

    private sealed class GattOp {
        data class WriteChar(val char: BluetoothGattCharacteristic, val data: ByteArray) : GattOp()
        data class EnableNotify(val char: BluetoothGattCharacteristic) : GattOp()
        data class RequestMtu(val mtu: Int) : GattOp()
    }

    private val prefs = appContext.getSharedPreferences("bee_recorder_prefs", Context.MODE_PRIVATE)
    private val bleThread = HandlerThread("BeeBLEThread").apply { start() }
    private val bleHandler = Handler(bleThread.looper)
    private val ioExecutor = Executors.newSingleThreadExecutor { r -> Thread(r, "BeeSegmentIO") }

    private val btManager = appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    private val btAdapter: BluetoothAdapter? get() = btManager?.adapter

    private val baseDir = File(appContext.filesDir, "BeeData").apply { mkdirs() }
    private val logsDir = File(baseDir, "Logs").apply { mkdirs() }
    val eventLogFile = File(logsDir, "bee_events.log")

    @Volatile private var secrets: BeeSecrets? = BeeSecrets.loadBestAvailable(appContext)
    private val writer = RecordingSegmentWriter(baseDir)
    private val bookmarkStore = BookmarkStore(baseDir)
    private val meetingStore = MeetingStore(baseDir)
    private val reassembler = AdtsReassembler(warmupRemaining = 3)
    private val adtsDecoder = AdtsFrameDecoder()
    private val vadEngine = SpeechVADEngine(appContext)
    private val macSync: MacLanSyncBridge

    private val _uiState = MutableStateFlow(BeeUiState())
    val uiState: StateFlow<BeeUiState> = _uiState.asStateFlow()

    private val _telemetry = MutableStateFlow(BeeTelemetryState(isNeuralVadLoaded = vadEngine.isNeuralReady))
    val telemetry: StateFlow<BeeTelemetryState> = _telemetry.asStateFlow()

    private val _logs = MutableStateFlow<List<LogEntry>>(emptyList())
    val logs: StateFlow<List<LogEntry>> = _logs.asStateFlow()

    // BLE state (bleThread only)
    private var gatt: BluetoothGatt? = null
    private var controlChar: BluetoothGattCharacteristic? = null
    private var audioChar: BluetoothGattCharacteristic? = null
    private val gattOpQueue = ArrayDeque<GattOp>()
    private var gattOpInFlight = false
    private var gattOpTimeoutRunnable: Runnable? = null

    private var savedAddress: String? = null
    private var sessionNonce: ByteArray? = null
    private var handshakeStep = HandshakeStep.NONE
    private var handshakeTimeoutRunnable: Runnable? = null
    private var controlNotifyRetries = 0
    private var scanCallback: ScanCallback? = null

    // Configurable settings (bleThread mirrors)
    private var internalDesiredRecording = true
    private var internalAutoReconnect = true
    private var internalSinglePressMuteEnabled = true
    private var internalDoublePressAction = BeeButtonAction.MARK_HIGHLIGHT
    private var internalHoldAction = BeeButtonAction.VOICE_MEMO
    private var internalSilenceSealSeconds = 45.0
    private var internalDisconnectAlertMinutes = 3
    private var internalRecordScheduleEnabled = false
    private var internalRecordScheduleStartMinute = 9 * 60
    private var internalRecordScheduleEndMinute = 23 * 60
    private var internalRecordScheduleWeekdays: Set<Int> = setOf(1, 2, 3, 4, 5, 6, 7)
    private var internalNightSleepActiveBySchedule = false
    private var internalNightSleepHandledWindowKey = ""

    // Voice memo & mute seal state
    private var internalVoiceMemoActive = false
    private var voiceMemoStartedAtMs = 0L
    private var voiceMemoWasMutedBefore = false
    private var voiceMemoFinishRunnable: Runnable? = null
    private var pendingMuteSealRunnable: Runnable? = null
    private var pendingBrightnessRunnable: Runnable? = null
    private var disconnectAlertRunnable: Runnable? = null
    private var lastAppStateWriteAtMs = 0L
    private var lastSinglePressOverrideAtMs = 0L
    private var lastMeetingButtonToggleAtMs = 0L

    // Telemetry & watchdog counters
    private var lastUIStatsFlushMs = 0L
    private var lastBLEActivityAtMs = System.currentTimeMillis()
    private var pendingHeartbeatSentAtMs: Long? = null
    private var lastBatteryPollAtMs = 0L
    private var internalIsCharging = false
    private var lastLoggedBatteryPercent: Int? = null
    private var lastLoggedBatteryMv: Int? = null
    private var lastLoggedCharging: Boolean? = null
    private var forceLogNextBatteryReading = true
    private var sampleRate = 16000
    private var internalPackets = 0
    private var internalFrames = 0
    private var internalBytes = 0L
    private var internalDecryptErrors = 0
    private var internalDisconnects = 0
    private var internalWatchdogs = 0
    private val internalLiveBucketLevelDbs = ArrayList<Float>(1200)
    private val internalLiveBucketModDbs = ArrayList<Float>(1200)
    private val liveSubBlockDbAccum = ArrayList<Float>(16)
    private var liveWaveAccumCount = 0
    private val preOpenFrameSubDbs = ArrayDeque<FloatArray>(64)

    private fun resetLiveWaveformAccumulatorOnQueue() {
        internalLiveBucketLevelDbs.clear()
        internalLiveBucketModDbs.clear()
        liveSubBlockDbAccum.clear()
        liveWaveAccumCount = 0
    }

    private fun appendLiveFrameSubDbsOnQueue(subDbs: FloatArray) {
        if (subDbs.isEmpty()) return
        for (db in subDbs) liveSubBlockDbAccum.add(db)
        liveWaveAccumCount += 1
        if (liveWaveAccumCount >= 4) {
            val (lvl, mod) = AudioWaveformCache.summarizeBucket(liveSubBlockDbAccum)
            internalLiveBucketLevelDbs.add(lvl)
            internalLiveBucketModDbs.add(mod)
            liveSubBlockDbAccum.clear()
            liveWaveAccumCount = 0
        }
    }

    private fun seedLiveWaveformFromPreOpenOnQueue(writtenFrames: Int) {
        if (preOpenFrameSubDbs.isEmpty()) return
        val take = writtenFrames.coerceIn(1, preOpenFrameSubDbs.size)
        val start = preOpenFrameSubDbs.size - take
        for (i in start until preOpenFrameSubDbs.size) {
            appendLiveFrameSubDbsOnQueue(preOpenFrameSubDbs[i])
        }
        preOpenFrameSubDbs.clear()
    }

    private fun commitLiveWaveformForSealedFileOnQueue(file: File, keptFraction: Double = 1.0) {
        val hasTrailing = liveWaveAccumCount > 0 && liveSubBlockDbAccum.isNotEmpty()
        val total = internalLiveBucketLevelDbs.size + if (hasTrailing) 1 else 0
        if (total == 0) return
        val fileSize = file.length()
        if (fileSize < 16L) return
        val lvls = FloatArray(total)
        val mods = FloatArray(total)
        for (i in internalLiveBucketLevelDbs.indices) {
            lvls[i] = internalLiveBucketLevelDbs[i]
            mods[i] = internalLiveBucketModDbs[i]
        }
        if (hasTrailing) {
            val (lvl, mod) = AudioWaveformCache.summarizeBucket(liveSubBlockDbAccum)
            lvls[total - 1] = lvl
            mods[total - 1] = mod
        }
        val bins128 = AudioWaveformCache.finalizeLiveBuckets(lvls, mods, keptFraction)
        AudioWaveformCache.store(bins128, file, fileSize)
    }

    private fun currentLiveDisplayBarsOnQueue(): List<Float> {
        if (!writer.hasOpenSegment) return emptyList()
        val hasTrailing = liveWaveAccumCount > 0 && liveSubBlockDbAccum.isNotEmpty()
        val total = internalLiveBucketLevelDbs.size + if (hasTrailing) 1 else 0
        if (total == 0) return emptyList()

        val lvls = FloatArray(total)
        val mods = FloatArray(total)
        for (i in internalLiveBucketLevelDbs.indices) {
            lvls[i] = internalLiveBucketLevelDbs[i]
            mods[i] = internalLiveBucketModDbs[i]
        }
        if (hasTrailing) {
            val (lvl, mod) = AudioWaveformCache.summarizeBucket(liveSubBlockDbAccum)
            lvls[total - 1] = lvl
            mods[total - 1] = mod
        }

        val normalized = AudioWaveformCache.normalizeVocalBuckets(
            levelDbs = lvls,
            modDbs = mods,
            isShortOrLiveStart = total < 40
        )
        val n = 104
        if (normalized.size <= n) {
            val out = FloatArray(n)
            for (i in normalized.indices) out[i] = normalized[i]
            return out.toList()
        }
        return AudioWaveformCache.downsample(normalized, n).toList()
    }

    // Catalog cache keyed by unique `fileName` (prevents any duplicate path entries)
    private val cachedSegmentsByFileName = LinkedHashMap<String, RecordedSegment>()

    var onServiceNotificationUpdate: (() -> Unit)? = null

    private val maintenanceRunnable = object : Runnable {
        override fun run() {
            runMaintenanceTick()
            bleHandler.postDelayed(this, 10_000L)
        }
    }

    private val bondReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                BluetoothDevice.ACTION_BOND_STATE_CHANGED -> {
                    @Suppress("DEPRECATION")
                    val dev = intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE) ?: return
                    val state = intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.ERROR)
                    if (dev.address == savedAddress) {
                        bleHandler.post {
                            if (state == BluetoothDevice.BOND_BONDED) {
                                appendLog("PAIR", "系统蓝牙配对完成，继续握手")
                                val g = gatt
                                if (g != null && handshakeStep == HandshakeStep.WAITING_CONTROL_CCCD) {
                                    controlChar?.let { enqueueGattOp(GattOp.EnableNotify(it)) }
                                }
                            }
                        }
                    }
                }
                BluetoothAdapter.ACTION_STATE_CHANGED -> {
                    val state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)
                    bleHandler.post {
                        if (state == BluetoothAdapter.STATE_ON) {
                            appendLog("BLE", "系统蓝牙已就绪")
                            if (internalAutoReconnect && savedAddress != null && gatt == null) {
                                connectToSavedAddress("蓝牙开启自动回连")
                            }
                        } else if (state == BluetoothAdapter.STATE_OFF) {
                            appendLog("WARN", "手机蓝牙已关闭")
                            flushSegmentAndRefreshUI("蓝牙关闭")
                            scheduleDisconnectAlertIfNeeded()
                            updatePhase(ConnectionPhase.BLUETOOTH_UNAVAILABLE)
                        }
                    }
                }
            }
        }
    }

    init {
        AudioWaveformCache.init(appContext.cacheDir)
        internalDesiredRecording = prefs.getBoolean(KEY_DESIRED_RECORDING, true)
        internalAutoReconnect = prefs.getBoolean(KEY_AUTO_RECONNECT, true)
        internalSinglePressMuteEnabled = prefs.getBoolean(KEY_SINGLE_PRESS_MUTE, true)
        internalDoublePressAction = BeeButtonAction.fromRaw(prefs.getString(KEY_DOUBLE_PRESS_ACTION, null), BeeButtonAction.MARK_HIGHLIGHT)
        internalHoldAction = BeeButtonAction.fromRaw(prefs.getString(KEY_HOLD_ACTION, null), BeeButtonAction.VOICE_MEMO)
        // Legacy software-only silence seal is retired in favor of hardware HW_VAD sleep
        internalSilenceSealSeconds = 0.0
        prefs.edit().putInt(KEY_SILENCE_SEAL_SECONDS, 0).apply()
        internalDisconnectAlertMinutes = prefs.getInt(KEY_DISCONNECT_ALERT_MINUTES, 3)
        internalRecordScheduleEnabled = prefs.getBoolean(KEY_NIGHT_SLEEP_ENABLED, false)
        if (prefs.contains(KEY_RECORD_SCHEDULE_START_MINUTE) || prefs.contains(KEY_RECORD_SCHEDULE_END_MINUTE)) {
            internalRecordScheduleStartMinute = prefs.getInt(KEY_RECORD_SCHEDULE_START_MINUTE, 9 * 60).coerceIn(0, 1439)
            internalRecordScheduleEndMinute = prefs.getInt(KEY_RECORD_SCHEDULE_END_MINUTE, 23 * 60).coerceIn(0, 1439)
        } else if (internalRecordScheduleEnabled ||
            prefs.contains(KEY_LEGACY_NIGHT_SLEEP_START_MINUTE) ||
            prefs.contains(KEY_LEGACY_NIGHT_SLEEP_END_MINUTE)
        ) {
            // Lossless migration from legacy negative sleep window (sleepStart..sleepEnd) -> positive record window (sleepEnd..sleepStart)
            val legacySleepStart = prefs.getInt(KEY_LEGACY_NIGHT_SLEEP_START_MINUTE, 0).coerceIn(0, 1439)
            val legacySleepEnd = prefs.getInt(KEY_LEGACY_NIGHT_SLEEP_END_MINUTE, 9 * 60).coerceIn(0, 1439)
            internalRecordScheduleStartMinute = legacySleepEnd
            internalRecordScheduleEndMinute = legacySleepStart
            prefs.edit()
                .putInt(KEY_RECORD_SCHEDULE_START_MINUTE, legacySleepEnd)
                .putInt(KEY_RECORD_SCHEDULE_END_MINUTE, legacySleepStart)
                .apply()
        }
        if (prefs.contains(KEY_NIGHT_SLEEP_RECORD_WEEKDAYS)) {
            internalRecordScheduleWeekdays = weekdaysFromBitmask(prefs.getInt(KEY_NIGHT_SLEEP_RECORD_WEEKDAYS, 0x7F))
        }
        internalNightSleepActiveBySchedule = prefs.getBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, false)
        internalNightSleepHandledWindowKey = prefs.getString(KEY_NIGHT_SLEEP_HANDLED_WINDOW_KEY, "") ?: ""
        prefs.edit().remove("bee.hwVadSleep.enabled").remove("bee.hwVadSleep.seconds").apply()
        savedAddress = prefs.getString(KEY_DEVICE_ADDRESS, null)
        sessionNonce = prefs.getString(KEY_SESSION_NONCE_HEX, null)?.hexToByteArray()?.takeIf { it.size == 12 }
        val savedManualHost = prefs.getString(KEY_MAC_MANUAL_HOST, "") ?: ""
        val savedMeeting = prefs.getString(KEY_ACTIVE_MEETING, null)?.let(ActiveMeetingDraft::fromJson)

        val initSecrets = secrets
        val loaded = initSecrets?.aesCtrKey != null && initSecrets.sealedToken != null
        val initBookmarks = bookmarkStore.loadAll()
        val initTodayBms = bookmarkStore.todayCount()
        val initMeetings = meetingStore.loadAll()

        macSync = MacLanSyncBridge(appContext, initSecrets?.aesCtrKeyHex, savedManualHost).apply {
            onStatusChange = { st -> _uiState.update { it.copy(macSyncStatus = st) } }
            onManualFeedback = { fb -> _uiState.update { it.copy(macManualSyncFeedback = fb) } }
            onLog = { lvl, msg -> bleHandler.post { appendLog(lvl, msg) } }
            onMacDiscovered = { syncToMacNow("发现 Mac 自动同步", isManual = false) }
        }

        _uiState.value = BeeUiState(
            desiredRecording = internalDesiredRecording,
            autoReconnect = internalAutoReconnect,
            singlePressMuteEnabled = internalSinglePressMuteEnabled,
            doublePressAction = internalDoublePressAction,
            holdAction = internalHoldAction,
            silenceSealSeconds = internalSilenceSealSeconds.toInt(),
            disconnectAlertMinutes = internalDisconnectAlertMinutes,
            recordScheduleEnabled = internalRecordScheduleEnabled,
            recordScheduleStartMinute = internalRecordScheduleStartMinute,
            recordScheduleEndMinute = internalRecordScheduleEndMinute,
            recordScheduleWeekdays = internalRecordScheduleWeekdays,
            isInNightSleep = internalRecordScheduleEnabled && internalNightSleepActiveBySchedule && !internalDesiredRecording,
            macManualHost = savedManualHost,
            hasBondedDevice = savedAddress != null,
            secretsLoaded = loaded,
            deviceIdText = secrets?.deviceIdHex ?: "未加载密钥",
            bookmarks = initBookmarks,
            todayBookmarkCount = initTodayBms,
            activeMeeting = savedMeeting,
            meetings = initMeetings
        )
        _telemetry.update { it.copy(silenceThresholdSeconds = internalSilenceSealSeconds.toInt()) }

        appendLog("INIT", "Android Bee 启动 (V1.4) | 密钥=${if (loaded) "已加载" else "缺失"} | VAD=${if (vadEngine.isNeuralReady) "Silero ONNX" else "能量兜底"} | 已绑设备=${if (savedAddress != null) "有" else "无"}")

        val filter = IntentFilter().apply {
            addAction(BluetoothDevice.ACTION_BOND_STATE_CHANGED)
            addAction(BluetoothAdapter.ACTION_STATE_CHANGED)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            appContext.registerReceiver(bondReceiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            appContext.registerReceiver(bondReceiver, filter)
        }

        scheduleFullSegmentRescan(syncReasonAfterScan = null)
        macSync.startDiscovery()
        bleHandler.postDelayed(maintenanceRunnable, 10_000L)
    }

    fun importSecrets(rawJson: String): Result<BeeSecrets> {
        val parsed = BeeSecrets.parseAndValidate(rawJson).getOrElse { return Result.failure(it) }
        return try {
            BeeSecrets.saveToLocalStorage(appContext, parsed)
            bleHandler.post {
                secrets = parsed
                macSync.updateAuthKey(parsed.aesCtrKeyHex)
                appendLog("CFG", "已导入设备密钥 (ID=${parsed.deviceIdHex})")
                _uiState.update {
                    it.copy(
                        secretsLoaded = true,
                        deviceIdText = parsed.deviceIdHex
                    )
                }
                if (gatt != null && handshakeStep != HandshakeStep.READY) {
                    beginProtocolHandshake()
                }
            }
            Result.success(parsed)
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    fun clearImportedSecrets() {
        BeeSecrets.clearLocalStorage(appContext)
        val fallback = BeeSecrets.loadFromAssets(appContext)
        bleHandler.post {
            secrets = fallback
            macSync.updateAuthKey(fallback?.aesCtrKeyHex)
            val loaded = fallback?.aesCtrKey != null && fallback.sealedToken != null
            appendLog("CFG", if (loaded) "已清除导入密钥（回退至内置密钥）" else "已清除本地设备密钥")
            _uiState.update {
                it.copy(
                    secretsLoaded = loaded,
                    deviceIdText = fallback?.deviceIdHex ?: "未加载密钥"
                )
            }
        }
    }

    fun startIfBonded() {
        bleHandler.post {
            if (btAdapter?.isEnabled != true) {
                updatePhase(ConnectionPhase.BLUETOOTH_UNAVAILABLE)
                return@post
            }
            if (internalAutoReconnect && savedAddress != null && gatt == null) {
                connectToSavedAddress("启动自动回连已绑 Bee")
            }
        }
    }

    fun onAppBecameActive() {
        bleHandler.post {
            scheduleFullSegmentRescan(syncReasonAfterScan = "前台回醒同步")
            val g = gatt
            if (g != null && handshakeStep == HandshakeStep.READY) {
                sendHealthProbe(includeBattery = true, reason = "前台回醒探活")
            } else if (internalAutoReconnect && savedAddress != null && g == null && btAdapter?.isEnabled == true) {
                connectToSavedAddress("前台回醒重连")
            }
        }
    }

    fun bookmarkMarkers(segment: RecordedSegment, effectiveDuration: Double? = null): List<SegmentBookmarkMarker> {
        val startSec = segment.createdAtMs / 1000.0
        val dur = max(effectiveDuration ?: segment.durationSeconds, 0.0)
        val endSec = startSec + dur + 1.0
        val fmt = SimpleDateFormat("HH:mm:ss", Locale.US)

        return _uiState.value.bookmarks.mapNotNull { bm ->
            val bmSec = bm.epochMs / 1000.0
            val matchesFile = bm.activeFile == segment.fileName
            val matchesTime = bmSec >= startSec - 0.5 && bmSec <= endSec
            if (matchesFile || matchesTime) {
                val rawOffset = bm.audioOffsetSeconds ?: max(0.0, bmSec - startSec)
                val safeMax = if (dur > 0.2) dur - 0.1 else dur
                val clamped = if (dur > 0) rawOffset.coerceIn(0.0, safeMax) else max(0.0, rawOffset)
                SegmentBookmarkMarker(
                    id = bm.epochMs,
                    offsetSeconds = clamped,
                    wallClockText = fmt.format(Date(bm.epochMs))
                )
            } else null
        }
    }

    // MARK: - Settings Setters

    fun setSinglePressMuteEnabled(enabled: Boolean) {
        bleHandler.post {
            internalSinglePressMuteEnabled = enabled
            prefs.edit().putBoolean(KEY_SINGLE_PRESS_MUTE, enabled).apply()
            appendLog("CFG", "机身单击录音/静音 -> ${if (enabled) "启用" else "禁用（防误触锁定）"}")
            _uiState.update { it.copy(singlePressMuteEnabled = enabled) }
        }
    }

    fun setDoublePressAction(action: BeeButtonAction) {
        bleHandler.post {
            internalDoublePressAction = action
            prefs.edit().putString(KEY_DOUBLE_PRESS_ACTION, action.rawValue).apply()
            appendLog("CFG", "机身双击动作 -> ${action.title}")
            _uiState.update { it.copy(doublePressAction = action) }
        }
    }

    fun setHoldAction(action: BeeButtonAction) {
        bleHandler.post {
            internalHoldAction = action
            prefs.edit().putString(KEY_HOLD_ACTION, action.rawValue).apply()
            appendLog("CFG", "机身长按动作 -> ${action.title}")
            _uiState.update { it.copy(holdAction = action) }
        }
    }

    fun setSilenceSealSeconds(seconds: Int) {
        bleHandler.post {
            internalSilenceSealSeconds = seconds.toDouble()
            prefs.edit().putInt(KEY_SILENCE_SEAL_SECONDS, seconds).apply()
            writer.onSilenceThresholdChanged(internalSilenceSealSeconds)
            appendLog("CFG", "静音自动封段 -> ${if (seconds > 0) "${seconds}秒" else "关闭（连续录制）"}")
            _uiState.update { it.copy(silenceSealSeconds = seconds) }
            _telemetry.update { it.copy(silenceThresholdSeconds = seconds) }
        }
    }

    fun setDisconnectAlertMinutes(minutes: Int) {
        bleHandler.post {
            internalDisconnectAlertMinutes = minutes
            prefs.edit().putInt(KEY_DISCONNECT_ALERT_MINUTES, minutes).apply()
            if (minutes == 0) cancelDisconnectAlert()
            appendLog("CFG", "断连提醒阈值 -> ${if (minutes > 0) "${minutes}分钟" else "关闭"}")
            _uiState.update { it.copy(disconnectAlertMinutes = minutes) }
        }
    }

    fun setMacManualHost(host: String) {
        val trimmed = host.trim()
        prefs.edit().putString(KEY_MAC_MANUAL_HOST, trimmed).apply()
        _uiState.update { it.copy(macManualHost = trimmed) }
        macSync.setManualHost(trimmed)
    }

    fun syncToMacNow(reason: String = "手动同步", isManual: Boolean = true) {
        ioExecutor.execute {
            val snapshot = cachedSegmentsByFileName.values.sortedByDescending { it.createdAtMs }
            val activeName = _uiState.value.activeRecordingFileName
            macSync.syncNow(
                segments = snapshot,
                excludingActiveFileName = activeName,
                bookmarksFile = bookmarkStore.file,
                meetingsFile = meetingStore.file,
                reason = reason,
                isManual = isManual
            )
        }
    }

    fun triggerMacMinutesNow() {
        macSync.triggerMinutesNow()
    }

    // MARK: - Hardware Controls (LED Brightness & Bitrate)

    fun queryLedBrightness() {
        bleHandler.post {
            if (gatt != null && handshakeStep == HandshakeStep.READY) {
                controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqGetBrightness())) }
            }
        }
    }

    fun setLedBrightness(percent: Int, immediate: Boolean) {
        val clamped = percent.coerceIn(0, 100)
        _uiState.update { it.copy(ledBrightness = clamped) }
        bleHandler.post {
            pendingBrightnessRunnable?.let { bleHandler.removeCallbacks(it) }
            val task = Runnable {
                if (gatt != null && handshakeStep == HandshakeStep.READY) {
                    controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqSetBrightness(clamped))) }
                }
            }
            if (immediate) {
                task.run()
            } else {
                pendingBrightnessRunnable = task
                bleHandler.postDelayed(task, 120L)
            }
        }
    }

    fun queryAudioBitrate() {
        bleHandler.post {
            if (gatt != null && handshakeStep == HandshakeStep.READY) {
                controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqGetBitrate())) }
            }
        }
    }

    fun setAudioBitrate(bps: Int) {
        val clamped = bps.coerceIn(4000, 64000)
        _uiState.update { it.copy(audioBitrate = clamped) }
        bleHandler.post {
            if (gatt != null && handshakeStep == HandshakeStep.READY) {
                controlChar?.let {
                    enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqSetBitrate(clamped)))
                    enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqGetBitrate()))
                }
                appendLog("CFG", "设置硬件录音码率 -> ${clamped / 1000} kbps")
            }
        }
    }

    // MARK: - Public Recording / Bookmark / Meeting / Trash Controls

    fun probeNow() {
        bleHandler.post {
            if (gatt == null || handshakeStep != HandshakeStep.READY) {
                appendLog("WARN", "设备未连接，尝试触发重连")
                reconnectNow()
                return@post
            }
            forceLogNextBatteryReading = true
            sendHealthProbe(includeBattery = true, reason = "手动探活与刷新电量")
        }
    }

    fun markHighlightNow(source: String = "manual_button") {
        bleHandler.post {
            recordHighlightBookmarkOnQueue(source)
        }
    }

    fun deleteBookmark(epochMs: Long) {
        bleHandler.post {
            if (bookmarkStore.delete(epochMs) != null) {
                val all = bookmarkStore.loadAll()
                val today = bookmarkStore.todayCount()
                appendLog("MARK", "已删除重点标记 epoch=$epochMs")
                _uiState.update { it.copy(bookmarks = all, todayBookmarkCount = today) }
                syncToMacNow("删除重点同步", isManual = false)
            }
        }
    }

    fun startMeeting(source: String = "manual_button") {
        bleHandler.post {
            startMeetingOnQueue(source)
        }
    }

    private fun startMeetingOnQueue(source: String) {
        if (_uiState.value.activeMeeting != null) return
        if (writer.hasOpenSegment && !internalVoiceMemoActive) {
            flushSegmentAndRefreshUI("开始会议切段")
        }
        writer.clearPreRollBuffer()
        val nowMs = System.currentTimeMillis()
        val draft = ActiveMeetingDraft(
            startedAtEpochMs = nowMs,
            completedSegments = emptyList(),
            currentSegmentStartEpochMs = nowMs,
            source = source
        )
        prefs.edit().putString(KEY_ACTIVE_MEETING, draft.toJson()).apply()
        _uiState.update { it.copy(activeMeeting = draft) }
        appendLog("MEET", "开始会议标记 ($source)")
        if (!internalDesiredRecording) {
            setDesiredRecordingOnQueue(true, source = "开始会议自动恢复录音")
        }
    }

    fun toggleMeetingPause(source: String = "manual_button") {
        bleHandler.post {
            val cur = _uiState.value.activeMeeting ?: return@post
            val nowMs = System.currentTimeMillis()
            val next = if (cur.isActivelyRecording) {
                val seg = BeeMeetingSegment(cur.currentSegmentStartEpochMs!!, nowMs)
                cur.copy(
                    completedSegments = cur.completedSegments + seg,
                    currentSegmentStartEpochMs = null
                )
            } else {
                cur.copy(currentSegmentStartEpochMs = nowMs)
            }
            prefs.edit().putString(KEY_ACTIVE_MEETING, next.toJson()).apply()
            _uiState.update { it.copy(activeMeeting = next) }
            if (writer.hasOpenSegment && !internalVoiceMemoActive) {
                flushSegmentAndRefreshUI(if (next.isPaused) "暂停会议切段" else "继续会议切段")
            }
            writer.clearPreRollBuffer()
            appendLog("MEET", if (next.isPaused) "暂停会议" else "继续会议")
            if (next.isActivelyRecording && !internalDesiredRecording) {
                setDesiredRecordingOnQueue(true, source = "继续会议自动恢复录音")
            }
        }
    }

    fun endMeeting(source: String = "manual_button") {
        bleHandler.post {
            endMeetingOnQueue(source)
        }
    }

    private fun endMeetingOnQueue(source: String): BeeMeeting? {
        val cur = _uiState.value.activeMeeting ?: return null
        val nowMs = System.currentTimeMillis()
        val finalSegs = cur.completedSegments.toMutableList()
        if (cur.currentSegmentStartEpochMs != null && nowMs > cur.currentSegmentStartEpochMs) {
            finalSegs.add(BeeMeetingSegment(cur.currentSegmentStartEpochMs, nowMs))
        }
        prefs.edit().remove(KEY_ACTIVE_MEETING).apply()
        _uiState.update { it.copy(activeMeeting = null) }

        // Seal active audio slice FIRST so we can verify whether the meeting has any valid audio slice.
        if (writer.hasOpenSegment && !internalVoiceMemoActive) {
            flushSegmentAndRefreshUI("结束会议切段")
        }
        writer.clearPreRollBuffer()

        if (finalSegs.isEmpty()) {
            appendLog("MEET", "结束会议标记（无有效时长，已自动取消）")
            return null
        }

        val candidate = BeeMeeting.make(finalSegs, cur.source)
        val hasAudio = RecordingSegmentWriter.hasAnyOverlappingSegment(
            meeting = candidate,
            recordingsRoot = writer.recordingsRoot,
            activeFileName = writer.activeFileName
        )
        if (!hasAudio) {
            appendLog("MEET", "结束会议标记（时间窗内无有效录音切片，已自动取消）")
            return null
        }

        meetingStore.append(candidate)
        val all = meetingStore.loadAll()
        _uiState.update { it.copy(meetings = all) }
        appendLog("MEET", "结束会议 ($source) -> id=${candidate.id.take(8)} (${finalSegs.size} 段)")
        syncToMacNow("会议结束同步", isManual = false)
        return candidate
    }

    fun deleteMeeting(id: String) {
        bleHandler.post {
            if (meetingStore.delete(id) != null) {
                val all = meetingStore.loadAll()
                appendLog("MEET", "已删除会议标记 id=${id.take(8)}")
                _uiState.update { it.copy(meetings = all) }
                syncToMacNow("删除会议同步", isManual = false)
            }
        }
    }

    fun nextContiguousSegment(after: RecordedSegment): RecordedSegment? {
        if (after.isVoiceMemo) return null
        val snapshot = _uiState.value
        val dayOrdered = snapshot.segments
            .filter { it.dateFolder == after.dateFolder && !it.isVoiceMemo && it.fileName != snapshot.activeRecordingFileName }
            .sortedBy { it.createdAtMs }
        val idx = dayOrdered.indexOfFirst { it.fileName == after.fileName }
        if (idx < 0 || idx + 1 >= dayOrdered.size) return null
        val next = dayOrdered[idx + 1]
        val sameMeeting = snapshot.meetings.any { it.overlaps(after) && it.overlaps(next) }
        if (sameMeeting) return next
        val curEndMs = after.createdAtMs + (max(after.durationSeconds, 0.0) * 1000.0).toLong()
        val gapMs = next.createdAtMs - curEndMs
        return if (gapMs in -10_000L..180_000L) next else null
    }

    fun toggleDesiredRecording() {
        bleHandler.post {
            if (_uiState.value.isMeetingActivelyRecording) return@post
            setDesiredRecordingOnQueue(!internalDesiredRecording, source = "屏幕操作")
        }
    }

    fun splitSegmentNow() {
        bleHandler.post {
            flushSegmentAndRefreshUI("手动切段保存")
        }
    }

    fun toggleAutoReconnect() {
        bleHandler.post {
            val next = !internalAutoReconnect
            internalAutoReconnect = next
            prefs.edit().putBoolean(KEY_AUTO_RECONNECT, next).apply()
            _uiState.update { it.copy(autoReconnect = next) }

            if (!next) {
                appendLog("CTRL", "关闭后台自动重连并主动断开")
                cancelDisconnectAlert()
                flushSegmentAndRefreshUI("主动断开")
                closeGatt()
                updatePhase(ConnectionPhase.IDLE)
            } else {
                appendLog("CTRL", "开启后台自动重连")
                reconnectNow()
            }
        }
    }

    fun startScanAndPair() {
        bleHandler.post {
            val adapter = btAdapter
            if (adapter == null || !adapter.isEnabled) {
                appendLog("WARN", "蓝牙未开启，无法扫描")
                updatePhase(ConnectionPhase.BLUETOOTH_UNAVAILABLE)
                return@post
            }
            internalAutoReconnect = true
            prefs.edit().putBoolean(KEY_AUTO_RECONNECT, true).apply()
            closeGatt()
            stopScanInternal()

            appendLog("SCAN", "开始扫描 Bee Frontier（如需新配对，请按机身键 5 下进入蓝绿快闪）")
            val cb = object : ScanCallback() {
                override fun onScanResult(callbackType: Int, result: ScanResult) {
                    val match = BeeProtocol.looksLikeBee(result.device.name, result.scanRecord)
                    if (!match.matched) return
                    bleHandler.post {
                        if (scanCallback == null) return@post
                        stopScanInternal()
                        val addr = result.device.address
                        val bondedDesc = match.bondedFlag?.let { if (it == 0) "未绑定(00)" else "已绑定(01)" } ?: "未知"
                        appendLog("SCAN", "发现 Bee ($addr) RSSI=${result.rssi}dBm 绑定态=$bondedDesc")
                        savedAddress = addr
                        prefs.edit().putString(KEY_DEVICE_ADDRESS, addr).apply()
                        _uiState.update { it.copy(hasBondedDevice = true) }
                        connectDevice(result.device, autoConnect = false, reason = "扫描命中")
                    }
                }

                override fun onScanFailed(errorCode: Int) {
                    bleHandler.post {
                        appendLog("ERR", "蓝牙扫描失败 errorCode=$errorCode")
                        stopScanInternal()
                        updatePhase(ConnectionPhase.IDLE)
                    }
                }
            }
            scanCallback = cb
            val settings = ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                .build()
            adapter.bluetoothLeScanner?.startScan(null, settings, cb)
            _uiState.update { it.copy(isScanning = true, autoReconnect = true, phase = ConnectionPhase.SCANNING) }
            onServiceNotificationUpdate?.invoke()
        }
    }

    fun stopScan() {
        bleHandler.post {
            stopScanInternal()
            if (gatt == null) updatePhase(ConnectionPhase.IDLE)
        }
    }

    fun reconnectNow() {
        bleHandler.post {
            if (btAdapter?.isEnabled != true) {
                appendLog("WARN", "蓝牙未就绪，无法重连")
                updatePhase(ConnectionPhase.BLUETOOTH_UNAVAILABLE)
                return@post
            }
            internalAutoReconnect = true
            prefs.edit().putBoolean(KEY_AUTO_RECONNECT, true).apply()
            _uiState.update { it.copy(autoReconnect = true) }

            if (savedAddress != null) {
                connectToSavedAddress("手动触发重连")
            } else {
                startScanAndPair()
            }
        }
    }

    fun forgetSavedDevice() {
        bleHandler.post {
            stopScanInternal()
            cancelDisconnectAlert()
            flushSegmentAndRefreshUI("解绑设备")
            closeGatt()
            savedAddress = null
            sessionNonce = null
            internalVoiceMemoActive = false
            prefs.edit()
                .remove(KEY_DEVICE_ADDRESS)
                .remove(KEY_SESSION_NONCE_HEX)
                .apply()
            appendLog("CTRL", "已清除本 App 绑定的 Bee 记录（如需重配，请在系统蓝牙设置中取消配对）")
            _uiState.update {
                it.copy(
                    isScanning = false,
                    hasBondedDevice = false,
                    isRecordingVoiceMemo = false,
                    phase = ConnectionPhase.IDLE,
                    deviceStateText = "—",
                    batteryPercent = null,
                    batteryMillivolts = null,
                    isCharging = false
                )
            }
            onServiceNotificationUpdate?.invoke()
        }
    }

    fun refreshSegments() {
        scheduleFullSegmentRescan(syncReasonAfterScan = null)
    }

    fun deleteSegment(segment: RecordedSegment) {
        bleHandler.post {
            val trashed = writer.moveToTrash(segment)
            if (trashed != null) {
                appendLog("TRASH", "移入回收站 -> ${trashed.name}")
            }
            publishActiveTelemetryOnQueue()
            ioExecutor.execute {
                cachedSegmentsByFileName.remove(segment.fileName)
                val list = cachedSegmentsByFileName.values.sortedByDescending { it.createdAtMs }
                _uiState.update { it.copy(segments = list) }
                val trashedItems = refreshTrashOnIO()
                val changedMeetings = reconcileFinishedMeetingsOnIO(list, trashedItems)
                if (changedMeetings) {
                    syncToMacNow("会议随切片移入回收站", isManual = false)
                }
            }
        }
    }

    fun restoreTrashedSegment(item: TrashedSegment) {
        ioExecutor.execute {
            val restored = RecordingSegmentWriter.restoreTrashedSegment(item, writer.recordingsRoot)
            if (restored != null) {
                val restoredSeg = RecordingSegmentWriter.buildSegment(restored)
                if (restoredSeg != null) {
                    val restoredMeetings = meetingStore.restoreMatching(restoredSeg)
                    if (restoredMeetings.isNotEmpty()) {
                        val allMeetings = meetingStore.loadAll()
                        _uiState.update { it.copy(meetings = allMeetings) }
                        bleHandler.post {
                            for (m in restoredMeetings) {
                                appendLog("TRASH", "已随切片恢复会议标记 -> ${m.formattedStartTime}-${m.formattedEndTime}")
                            }
                        }
                    }
                }
                bleHandler.post {
                    appendLog("TRASH", "已从回收站恢复 -> ${restored.name}")
                    upsertSegmentInCatalogAsync(restored, syncReason = "回收站恢复")
                }
            }
            refreshTrashOnIO()
        }
    }

    fun permanentlyDeleteTrashed(item: TrashedSegment) {
        ioExecutor.execute {
            RecordingSegmentWriter.permanentlyDeleteTrashed(item)
            val remainingTrashed = refreshTrashOnIO()
            meetingStore.pruneTrashedMeetings(remainingTrashed, cachedSegmentsByFileName.values.toList())
            bleHandler.post { appendLog("TRASH", "已彻底删除 -> ${item.fileName}") }
        }
    }

    fun emptyTrash() {
        ioExecutor.execute {
            RecordingSegmentWriter.emptyTrash(writer.trashRoot)
            meetingStore.emptyTrash()
            bleHandler.post { appendLog("TRASH", "已清空回收站") }
            refreshTrashOnIO()
        }
    }

    // MARK: - BLE Internal Connection & Serialized GATT Queue

    private fun stopScanInternal() {
        val cb = scanCallback ?: return
        scanCallback = null
        try {
            btAdapter?.bluetoothLeScanner?.stopScan(cb)
        } catch (_: Exception) {}
        _uiState.update { it.copy(isScanning = false) }
    }

    private fun connectToSavedAddress(reason: String) {
        val addr = savedAddress ?: return
        val adapter = btAdapter ?: return
        val dev = try { adapter.getRemoteDevice(addr) } catch (_: Exception) { return }
        connectDevice(dev, autoConnect = true, reason = reason)
    }

    private fun connectDevice(device: BluetoothDevice, autoConnect: Boolean, reason: String) {
        closeGatt()
        controlNotifyRetries = 0
        handshakeStep = HandshakeStep.NONE
        pendingHeartbeatSentAtMs = null
        appendLog("BLE", "发起持久连接 ($reason) -> ${device.address}")
        updatePhase(if (autoConnect) ConnectionPhase.WAITING_RECONNECT else ConnectionPhase.CONNECTING)
        gatt = device.connectGatt(appContext, autoConnect, gattCallback, BluetoothDevice.TRANSPORT_LE)
    }

    private fun closeGatt() {
        cancelHandshakeTimeout()
        gattOpTimeoutRunnable?.let { bleHandler.removeCallbacks(it) }
        gattOpTimeoutRunnable = null
        gattOpQueue.clear()
        gattOpInFlight = false
        controlChar = null
        audioChar = null
        handshakeStep = HandshakeStep.NONE
        pendingHeartbeatSentAtMs = null
        try { gatt?.disconnect() } catch (_: Exception) {}
        try { gatt?.close() } catch (_: Exception) {}
        gatt = null
    }

    private fun enqueueGattOp(op: GattOp) {
        gattOpQueue.addLast(op)
        if (!gattOpInFlight) drainNextGattOp()
    }

    private fun drainNextGattOp() {
        val g = gatt
        if (g == null) {
            gattOpQueue.clear()
            gattOpInFlight = false
            return
        }
        val op = gattOpQueue.removeFirstOrNull()
        if (op == null) {
            gattOpInFlight = false
            return
        }
        gattOpInFlight = true
        val ok = when (op) {
            is GattOp.RequestMtu -> g.requestMtu(op.mtu)
            is GattOp.WriteChar -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    g.writeCharacteristic(op.char, op.data, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == 0
                } else {
                    @Suppress("DEPRECATION")
                    op.char.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    @Suppress("DEPRECATION")
                    op.char.value = op.data
                    @Suppress("DEPRECATION")
                    g.writeCharacteristic(op.char)
                }
            }
            is GattOp.EnableNotify -> {
                g.setCharacteristicNotification(op.char, true)
                val cccd = op.char.getDescriptor(BeeProtocol.CCCD_UUID)
                if (cccd != null) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        g.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == 0
                    } else {
                        @Suppress("DEPRECATION")
                        cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                        @Suppress("DEPRECATION")
                        g.writeDescriptor(cccd)
                    }
                } else {
                    false
                }
            }
        }
        if (!ok) {
            gattOpInFlight = false
            bleHandler.postDelayed({ drainNextGattOp() }, 120L)
        } else {
            val timeout = Runnable {
                gattOpInFlight = false
                drainNextGattOp()
            }
            gattOpTimeoutRunnable = timeout
            bleHandler.postDelayed(timeout, 4_000L)
        }
    }

    private fun finishGattOp() {
        gattOpTimeoutRunnable?.let { bleHandler.removeCallbacks(it) }
        gattOpTimeoutRunnable = null
        gattOpInFlight = false
        drainNextGattOp()
    }

    private fun armHandshakeTimeout() {
        cancelHandshakeTimeout()
        val r = Runnable {
            if (handshakeStep != HandshakeStep.READY && gatt != null) {
                appendLog("WARN", "握手超时 (15s)，重新发起连接")
                closeGatt()
                if (internalAutoReconnect && savedAddress != null) {
                    bleHandler.postDelayed({ connectToSavedAddress("握手超时重试") }, 1500L)
                }
            }
        }
        handshakeTimeoutRunnable = r
        bleHandler.postDelayed(r, 15_000L)
    }

    private fun cancelHandshakeTimeout() {
        handshakeTimeoutRunnable?.let { bleHandler.removeCallbacks(it) }
        handshakeTimeoutRunnable = null
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            bleHandler.post {
                if (g !== gatt) {
                    try { g.close() } catch (_: Exception) {}
                    return@post
                }
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    lastBLEActivityAtMs = System.currentTimeMillis()
                    pendingHeartbeatSentAtMs = null
                    cancelDisconnectAlert()
                    appendLog("BLE", "GATT 连接成功 -> 请求 MTU 并发现服务")
                    updatePhase(ConnectionPhase.HANDSHAKING)
                    armHandshakeTimeout()
                    enqueueGattOp(GattOp.RequestMtu(247))
                } else {
                    internalDisconnects++
                    _uiState.update { it.copy(disconnectCount = internalDisconnects, isRecordingVoiceMemo = false) }
                    internalVoiceMemoActive = false
                    voiceMemoFinishRunnable?.let { bleHandler.removeCallbacks(it) }
                    pendingMuteSealRunnable?.let { bleHandler.removeCallbacks(it) }
                    appendLog("DISC", "蓝牙断开 (#$internalDisconnects, status=$status)")
                    flushSegmentAndRefreshUI("断连自动封存")
                    closeGatt()

                    if (internalAutoReconnect && savedAddress != null && btAdapter?.isEnabled == true) {
                        scheduleDisconnectAlertIfNeeded()
                        bleHandler.postDelayed({
                            if (internalAutoReconnect && gatt == null) {
                                connectToSavedAddress("断线自动重连")
                            }
                        }, 1500L)
                    } else {
                        updatePhase(ConnectionPhase.IDLE)
                    }
                }
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            bleHandler.post {
                if (g !== gatt) return@post
                appendLog("BLE", "MTU=$mtu (status=$status) -> 发现服务")
                finishGattOp()
                g.discoverServices()
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            bleHandler.post {
                if (g !== gatt) return@post
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    appendLog("ERR", "发现服务失败 status=$status")
                    return@post
                }
                val service = g.getService(BeeProtocol.SERVICE_UUID)
                if (service == null) {
                    appendLog("ERR", "未找到 Bee 主服务 UUID")
                    return@post
                }
                controlChar = service.getCharacteristic(BeeProtocol.CONTROL_CHARACTERISTIC_UUID)
                audioChar = service.getCharacteristic(BeeProtocol.AUDIO_CHARACTERISTIC_UUID)
                val ctrl = controlChar
                if (ctrl == null) {
                    appendLog("ERR", "未找到 Control 特征值")
                    return@post
                }
                handshakeStep = HandshakeStep.WAITING_CONTROL_CCCD
                appendLog("BLE", "开启控制通道通知（首次配对时系统会弹配对框）")
                enqueueGattOp(GattOp.EnableNotify(ctrl))
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            bleHandler.post {
                if (g !== gatt) return@post
                finishGattOp()
                val charUuid = descriptor.characteristic.uuid
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    if (charUuid == BeeProtocol.CONTROL_CHARACTERISTIC_UUID && controlNotifyRetries < 5) {
                        controlNotifyRetries++
                        appendLog("PAIR", "等待加密配对授权重试 ($controlNotifyRetries/5, status=$status)")
                        if (g.device.bondState == BluetoothDevice.BOND_NONE) {
                            try { g.device.createBond() } catch (_: Exception) {}
                        }
                        bleHandler.postDelayed({
                            if (gatt === g && handshakeStep == HandshakeStep.WAITING_CONTROL_CCCD) {
                                controlChar?.let { enqueueGattOp(GattOp.EnableNotify(it)) }
                            }
                        }, 2500L)
                        return@post
                    }
                    appendLog("ERR", "订阅特征失败 status=$status")
                    return@post
                }

                if (charUuid == BeeProtocol.CONTROL_CHARACTERISTIC_UUID) {
                    appendLog("BLE", "控制通道加密配对就绪")
                    beginProtocolHandshake()
                } else if (charUuid == BeeProtocol.AUDIO_CHARACTERISTIC_UUID) {
                    appendLog("AUDIO", "音频通知通道已激活")
                }
            }
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
            bleHandler.post {
                if (g !== gatt) return@post
                finishGattOp()
            }
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray) {
            val copy = value.copyOf()
            bleHandler.post {
                if (g !== gatt) return@post
                if (characteristic.uuid == BeeProtocol.AUDIO_CHARACTERISTIC_UUID) {
                    handleAudioPacket(copy)
                } else if (characteristic.uuid == BeeProtocol.CONTROL_CHARACTERISTIC_UUID) {
                    handleControlNotification(copy)
                }
            }
        }

        @Deprecated("Deprecated in API 33")
        override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) return
            @Suppress("DEPRECATION")
            val copy = characteristic.value?.copyOf() ?: return
            bleHandler.post {
                if (g !== gatt) return@post
                if (characteristic.uuid == BeeProtocol.AUDIO_CHARACTERISTIC_UUID) {
                    handleAudioPacket(copy)
                } else if (characteristic.uuid == BeeProtocol.CONTROL_CHARACTERISTIC_UUID) {
                    handleControlNotification(copy)
                }
            }
        }
    }

    private fun beginProtocolHandshake() {
        val ctrl = controlChar ?: return
        val token = secrets?.sealedToken
        if (token == null) {
            appendLog("ERR", "缺少 device_secrets.json 中的 sealed_token_hex")
            return
        }
        handshakeStep = HandshakeStep.WAITING_ENCRYPTION_KEY_ACK
        appendLog("AUTH", "发送 SKV1 密钥握手 (SetEncryptionKey)")
        enqueueGattOp(GattOp.WriteChar(ctrl, BeeProtocol.reqSetEncryptionKey(token)))
    }

    private fun handleControlNotification(data: ByteArray) {
        lastBLEActivityAtMs = System.currentTimeMillis()
        pendingHeartbeatSentAtMs = null
        val note = BeeProtocol.decode(data) ?: return

        // 1. SetEncryptionKey ACK
        val isKeyAck = note.code == BeeProtocol.RespCode.SET_ENCRYPTION_KEY_RESPONSE ||
            (note.code == BeeProtocol.RespCode.OK && note.echoedCommand == BeeProtocol.Cmd.SET_ENCRYPTION_KEY)
        if (isKeyAck && handshakeStep == HandshakeStep.WAITING_ENCRYPTION_KEY_ACK) {
            handshakeStep = HandshakeStep.WAITING_SESSION_NONCE
            appendLog("AUTH", "密钥通过，请求 Session Nonce")
            controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqGetSessionNonce())) }
            return
        }

        // 2. GetSessionNonce
        if (note.code == BeeProtocol.RespCode.OK && note.echoedCommand == BeeProtocol.Cmd.GET_SESSION_NONCE) {
            if (note.payload.size != 12) {
                appendLog("ERR", "Session Nonce 长度异常: ${note.payload.size}")
                return
            }
            sessionNonce = note.payload
            prefs.edit().putString(KEY_SESSION_NONCE_HEX, note.payload.toHexString()).apply()
            reassembler.reset(warmupFrames = 3)
            adtsDecoder.reset()
            vadEngine.reset()
            appendLog("AUTH", "拿到 12B Nonce (${note.payload.toHexString().take(8)}…) 并已持久化")
            handshakeStep = HandshakeStep.WAITING_INITIAL_STATE
            controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqGetDeviceState())) }
            return
        }

        // 3. GetBatteryAndChargeState
        if (note.code == BeeProtocol.RespCode.OK && note.echoedCommand == BeeProtocol.Cmd.GET_BATTERY_AND_CHARGE_STATE) {
            val reading = BeeProtocol.decodeBattery(note.payload, includesChargingByte = true)
            if (reading != null) {
                applyBatteryReading(reading)
            } else {
                appendLog("BAT", "电量回包为空或无法解析 raw=${note.payload.toHexString()}")
            }
            return
        }

        // 3b. Brightness & Bitrate responses
        if (note.code == BeeProtocol.RespCode.OK && note.echoedCommand == BeeProtocol.Cmd.GET_BRIGHTNESS) {
            BeeProtocol.decodeBrightness(note.payload)?.let { lvl ->
                _uiState.update { it.copy(ledBrightness = lvl) }
            }
            return
        }
        if (note.code == BeeProtocol.RespCode.OK && note.echoedCommand == BeeProtocol.Cmd.GET_BITRATE) {
            BeeProtocol.decodeBitrate(note.payload)?.let { bps ->
                _uiState.update { it.copy(audioBitrate = bps) }
            }
            return
        }

        // 4. GetDeviceState
        if (note.code == BeeProtocol.RespCode.OK && note.echoedCommand == BeeProtocol.Cmd.GET_DEVICE_STATE) {
            val (st, codec) = BeeProtocol.decodeDeviceState(note.payload)
            val fullText = "${st?.label ?: "未知"} · ${codec.label}"
            _uiState.update { it.copy(deviceStateText = fullText) }

            if (handshakeStep == HandshakeStep.WAITING_INITIAL_STATE) {
                if (internalDesiredRecording && st != BeeProtocol.DeviceState.RECORDING) {
                    handshakeStep = HandshakeStep.WAITING_RECORDING_STATE_CONFIRM
                    appendLog("STATE", "当前为 ${st?.label ?: "未知"}，下发切入 RECORDING 指令")
                    lastAppStateWriteAtMs = System.currentTimeMillis()
                    controlChar?.let {
                        enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqSetDeviceState(BeeProtocol.DeviceState.RECORDING)))
                        bleHandler.postDelayed({
                            controlChar?.let { c -> enqueueGattOp(GattOp.WriteChar(c, BeeProtocol.reqGetDeviceState())) }
                        }, 350L)
                    }
                    return
                }
                enableAudioStream(st)
                return
            }
            if (handshakeStep == HandshakeStep.WAITING_RECORDING_STATE_CONFIRM) {
                enableAudioStream(st)
                return
            }
            if (internalDesiredRecording && (st == BeeProtocol.DeviceState.SLEEP_HW_VAD || st == BeeProtocol.DeviceState.SLEEP_SW_VAD)) {
                appendLog("STATE", "检测到设备处于 ${st.label}，自动恢复为录音中")
                lastAppStateWriteAtMs = System.currentTimeMillis()
                controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqSetDeviceState(BeeProtocol.DeviceState.RECORDING))) }
                return
            }
            if (st == BeeProtocol.DeviceState.MUTE || st == BeeProtocol.DeviceState.SLEEP_HW_VAD || st == BeeProtocol.DeviceState.SLEEP_SW_VAD) {
                updatePhase(ConnectionPhase.CONNECTED_MUTED)
            } else if (st == BeeProtocol.DeviceState.RECORDING) {
                updatePhase(ConnectionPhase.STREAMING)
            }
            return
        }

        // 5. Unsolicited DeviceState change (physical single-press)
        if (note.code == BeeProtocol.RespCode.EVENT_DEVICE_STATE) {
            val (st, codec) = BeeProtocol.decodeDeviceState(note.payload)
            val nowMs = System.currentTimeMillis()
            val wasAppInitiated = (nowMs - lastAppStateWriteAtMs) < 1200L
            val lockOverride = !internalSinglePressMuteEnabled || _uiState.value.isMeetingActivelyRecording

            if (!wasAppInitiated && lockOverride && !internalVoiceMemoActive &&
                (st == BeeProtocol.DeviceState.MUTE || st == BeeProtocol.DeviceState.RECORDING)
            ) {
                val expected = if (internalDesiredRecording) BeeProtocol.DeviceState.RECORDING else BeeProtocol.DeviceState.MUTE
                if (st != expected && (nowMs - lastSinglePressOverrideAtMs) >= 800L) {
                    lastSinglePressOverrideAtMs = nowMs
                    lastAppStateWriteAtMs = nowMs
                    appendLog("BTN", "已拦截机身单击误触 (${st.label})，自动保持${if (expected == BeeProtocol.DeviceState.RECORDING) "录音" else "静音"}")
                    controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqSetDeviceState(expected))) }
                    return
                }
            }

            appendLog("EVENT", "硬件状态切换 -> ${st?.label ?: "未知"}")
            if (!wasAppInitiated && internalSinglePressMuteEnabled && !internalVoiceMemoActive) {
                if (st == BeeProtocol.DeviceState.MUTE) {
                    internalDesiredRecording = false
                    prefs.edit().putBoolean(KEY_DESIRED_RECORDING, false).apply()
                    _uiState.update { it.copy(desiredRecording = false) }
                    pendingMuteSealRunnable?.let { bleHandler.removeCallbacks(it) }
                    pendingMuteSealRunnable = null
                    reassembler.reset(warmupFrames = 0)
                    writer.clearPreRollBuffer()
                    flushSegmentAndRefreshUI("机身单击静音")
                } else if (st == BeeProtocol.DeviceState.RECORDING) {
                    internalDesiredRecording = true
                    prefs.edit().putBoolean(KEY_DESIRED_RECORDING, true).apply()
                    if (internalNightSleepActiveBySchedule) {
                        internalNightSleepActiveBySchedule = false
                        prefs.edit().putBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, false).apply()
                    }
                    _uiState.update { it.copy(desiredRecording = true, isInNightSleep = false) }
                }
            } else if ((st == BeeProtocol.DeviceState.MUTE || st == BeeProtocol.DeviceState.SLEEP_HW_VAD) && !internalVoiceMemoActive) {
                pendingMuteSealRunnable?.let { bleHandler.removeCallbacks(it) }
                pendingMuteSealRunnable = null
                reassembler.reset(warmupFrames = 0)
                writer.clearPreRollBuffer()
                flushSegmentAndRefreshUI("静音切段")
            }

            if (st == BeeProtocol.DeviceState.RECORDING) {
                reassembler.reset(warmupFrames = 3)
                adtsDecoder.reset()
                vadEngine.reset(preserveNoiseFloor = true)
            }
            _uiState.update { it.copy(deviceStateText = "${st?.label ?: "未知"} · ${codec.label}") }
            if (st == BeeProtocol.DeviceState.RECORDING) updatePhase(ConnectionPhase.STREAMING)
            else if (st == BeeProtocol.DeviceState.MUTE || st == BeeProtocol.DeviceState.SLEEP_HW_VAD || st == BeeProtocol.DeviceState.SLEEP_SW_VAD) {
                updatePhase(ConnectionPhase.CONNECTED_MUTED)
            }
            return
        }

        if (note.code == BeeProtocol.RespCode.EVENT_BATTERY_LEVEL) {
            BeeProtocol.decodeBattery(note.payload, includesChargingByte = false)?.let { applyBatteryReading(it) }
            evaluateNightSleepScheduleOnQueue(System.currentTimeMillis())
            return
        }

        if (note.code == BeeProtocol.RespCode.EVENT_CHARGING) {
            val charging = (note.payload.firstOrNull()?.toInt() ?: 0) != 0
            internalIsCharging = charging
            forceLogNextBatteryReading = true
            appendLog("BAT", "${if (charging) "开始充电" else "断开充电"} (raw=${note.payload.toHexString()})")
            _uiState.update { it.copy(isCharging = charging) }
            onServiceNotificationUpdate?.invoke()
            bleHandler.postDelayed({
                if (gatt != null && handshakeStep == HandshakeStep.READY) sendBatteryQuery()
            }, 1500L)
            return
        }

        if (note.code == BeeProtocol.RespCode.EVENT_BUTTON_DOUBLE_PRESS) {
            executeDiscreteButtonAction(internalDoublePressAction, "双击")
            return
        }

        if (note.code == BeeProtocol.RespCode.EVENT_BUTTON_HOLD) {
            val rawByte = note.payload.firstOrNull()?.toInt()?.and(0xFF)
            appendLog("BTN", "长按事件 0xA002 raw=${note.payload.toHexString().ifEmpty { "empty" }}")
            if (internalHoldAction == BeeButtonAction.VOICE_MEMO) {
                if (rawByte == 0 || rawByte == 2) {
                    endVoiceMemoOnQueue("松手结束")
                } else if (rawByte == 1) {
                    beginVoiceMemoOnQueue()
                } else {
                    if (internalVoiceMemoActive) endVoiceMemoOnQueue("松手结束") else beginVoiceMemoOnQueue()
                }
            } else if (rawByte == null || rawByte == 1) {
                executeDiscreteButtonAction(internalHoldAction, "长按")
            }
        }
    }

    private fun enableAudioStream(currentState: BeeProtocol.DeviceState?) {
        handshakeStep = HandshakeStep.READY
        cancelHandshakeTimeout()
        audioChar?.let {
            enqueueGattOp(GattOp.EnableNotify(it))
            appendLog("AUDIO", "已订阅音频流特征，开始实时接收并解密 AAC")
        }
        sendBatteryQuery()
        controlChar?.let {
            enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqGetBrightness()))
            enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqGetBitrate()))
        }
        val isRec = (currentState ?: if (internalDesiredRecording) BeeProtocol.DeviceState.RECORDING else BeeProtocol.DeviceState.MUTE) == BeeProtocol.DeviceState.RECORDING
        updatePhase(if (isRec) ConnectionPhase.STREAMING else ConnectionPhase.CONNECTED_MUTED)
    }

    private fun handleAudioPacket(raw: ByteArray) {
        val nowMs = System.currentTimeMillis()
        lastBLEActivityAtMs = nowMs
        pendingHeartbeatSentAtMs = null
        internalPackets++

        if (!internalDesiredRecording && !internalVoiceMemoActive && !writer.hasActiveCapture) {
            return
        }

        val key = secrets?.aesCtrKey
        val nonce = sessionNonce
        if (key == null || nonce == null) {
            internalDecryptErrors++
            return
        }

        try {
            val decrypted = BeeAudioDecryptor.decryptPacket(key, nonce, raw)
            val frames = reassembler.feed(decrypted)
            val allowNew = internalDesiredRecording || internalVoiceMemoActive
            val useVad = internalSilenceSealSeconds > 0 && !internalVoiceMemoActive && allowNew

            for (frame in frames) {
                if (frame.sampleRate > 0) sampleRate = frame.sampleRate
                if (!allowNew && !writer.hasActiveCapture) continue

                var speechDetected = true
                var speechOnset = false
                // Always decode consecutive ADTS frames so AAC-LC 50% MDCT overlap-add state remains coherent
                val pcmForWave = adtsDecoder.decode(frame.data, sampleRate)
                if (useVad) {
                    if (pcmForWave != null) {
                        val analysis = vadEngine.process(pcmForWave, sampleRate)
                        speechDetected = analysis.speechActive
                        speechOnset = analysis.speechOnsetTriggered
                    } else {
                        speechDetected = false
                        speechOnset = false
                    }
                }

                val frameSubDbs = if (pcmForWave != null) AudioWaveformCache.vocalSubBlockDbs(pcmForWave, sampleRate) else FloatArray(0)

                val res = writer.append(
                    frame = frame,
                    silenceThresholdSec = if (allowNew) internalSilenceSealSeconds else 0.0,
                    speechDetected = speechDetected,
                    speechOnset = speechOnset,
                    allowCreateNew = allowNew,
                    nowMs = nowMs
                )
                internalFrames += res.writtenFrames
                internalBytes += res.writtenBytes

                val sealedFileNow = res.sealedFile
                if (sealedFileNow != null) {
                    commitLiveWaveformForSealedFileOnQueue(sealedFileNow, writer.lastClosedKeptFraction)
                    resetLiveWaveformAccumulatorOnQueue()
                } else if (res.discardedFile != null) {
                    resetLiveWaveformAccumulatorOnQueue()
                }
                if (res.openedFile != null) {
                    if (frameSubDbs.isNotEmpty()) preOpenFrameSubDbs.addLast(frameSubDbs)
                    seedLiveWaveformFromPreOpenOnQueue(res.writtenFrames)
                } else if (writer.hasOpenSegment) {
                    appendLiveFrameSubDbsOnQueue(frameSubDbs)
                } else if (frameSubDbs.isNotEmpty()) {
                    preOpenFrameSubDbs.addLast(frameSubDbs)
                    while (preOpenFrameSubDbs.size > 64) preOpenFrameSubDbs.removeFirst()
                }

                res.sealedFile?.let { sealed ->
                    val reasonLabel = when (res.sealedReason) {
                        SegmentSealReason.SPEECH_SILENCE -> "人声安静切段"
                        SegmentSealReason.STREAM_SILENCE -> "静音自动封段"
                        SegmentSealReason.MAX_DURATION -> "10分钟自动切段"
                        null -> "分段封存"
                    }
                    appendLog("FILE", "$reasonLabel -> ${sealed.name}")
                    upsertSegmentInCatalogAsync(sealed, syncReason = reasonLabel)
                }
                res.discardedFile?.let { removeSegmentFromCatalogAsync(it) }
                res.openedFile?.let { opened ->
                    appendLog("FILE", "写入新音频分段 -> ${opened.name}")
                    publishActiveTelemetryOnQueue()
                    upsertSegmentInCatalogAsync(opened, syncReason = null)
                }
            }
        } catch (e: Exception) {
            internalDecryptErrors++
            if (internalDecryptErrors <= 5 || internalDecryptErrors % 50 == 0) {
                appendLog("ERR", "解密失败 #$internalDecryptErrors: ${e.localizedMessage}")
            }
        }

        if (nowMs - lastUIStatsFlushMs >= 500L) {
            lastUIStatsFlushMs = nowMs
            val isStandby = internalDesiredRecording && !internalVoiceMemoActive && internalSilenceSealSeconds > 0 && !writer.hasOpenSegment
            val silElapsed = writer.secondsSinceLastSpeech(nowMs)?.toInt() ?: 0
            val liveBars = currentLiveDisplayBarsOnQueue()
            writer.activeFileName?.let { activeName ->
                if (liveBars.isNotEmpty()) {
                    AudioWaveformCache.updateLivePreview(liveBars.toFloatArray(), activeName)
                }
            }
            _telemetry.value = BeeTelemetryState(
                totalPackets = internalPackets,
                totalFrames = internalFrames,
                totalBytes = internalBytes,
                currentSegmentFrames = writer.currentSegmentFrames,
                currentSegmentBytes = writer.currentSegmentBytes,
                decryptErrors = internalDecryptErrors,
                sampleRate = sampleRate,
                activeSegmentName = writer.activeFileName ?: if (isStandby) "监听待命" else "等待语音帧",
                isVoiceGateStandby = isStandby,
                silenceElapsedSeconds = silElapsed,
                silenceThresholdSeconds = internalSilenceSealSeconds.toInt(),
                isNeuralVadLoaded = vadEngine.isNeuralReady,
                liveWaveformBars = liveBars
            )
        }
    }

    // MARK: - Hold-to-Talk Voice Memo & Button Actions

    private fun beginVoiceMemoOnQueue() {
        voiceMemoFinishRunnable?.let { bleHandler.removeCallbacks(it) }
        voiceMemoFinishRunnable = null
        if (internalVoiceMemoActive) return
        internalVoiceMemoActive = true
        voiceMemoStartedAtMs = System.currentTimeMillis()
        voiceMemoWasMutedBefore = !internalDesiredRecording

        val (sealedPrev, discardedPrev) = writer.beginVoiceMemo()
        sealedPrev?.let { commitLiveWaveformForSealedFileOnQueue(it, writer.lastClosedKeptFraction) }
        resetLiveWaveformAccumulatorOnQueue()
        preOpenFrameSubDbs.clear()
        sealedPrev?.let { upsertSegmentInCatalogAsync(it, syncReason = "语音备忘切段") }
        discardedPrev?.let { removeSegmentFromCatalogAsync(it) }
        appendLog("MEMO", "开始语音备忘（松手保存）")
        _uiState.update { it.copy(isRecordingVoiceMemo = true) }

        if (voiceMemoWasMutedBefore && gatt != null) {
            lastAppStateWriteAtMs = System.currentTimeMillis()
            controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqSetDeviceState(BeeProtocol.DeviceState.RECORDING))) }
        }
    }

    private fun endVoiceMemoOnQueue(reason: String) {
        if (!internalVoiceMemoActive) return
        voiceMemoFinishRunnable?.let { bleHandler.removeCallbacks(it) }

        val work = Runnable {
            if (!internalVoiceMemoActive) return@Runnable
            internalVoiceMemoActive = false
            voiceMemoStartedAtMs = 0L

            val (saved, discarded) = writer.finishVoiceMemo()
            saved?.let { commitLiveWaveformForSealedFileOnQueue(it, writer.lastClosedKeptFraction) }
            resetLiveWaveformAccumulatorOnQueue()
            preOpenFrameSubDbs.clear()
            if (saved != null) {
                appendLog("MEMO", "语音备忘已保存 ($reason) -> ${saved.name}")
                upsertSegmentInCatalogAsync(saved, syncReason = "语音备忘保存")
            } else {
                appendLog("MEMO", "语音备忘未检测到有效语音帧，已跳过 ($reason)")
                discarded?.let { removeSegmentFromCatalogAsync(it) }
            }

            if (voiceMemoWasMutedBefore && gatt != null) {
                lastAppStateWriteAtMs = System.currentTimeMillis()
                controlChar?.let { enqueueGattOp(GattOp.WriteChar(it, BeeProtocol.reqSetDeviceState(BeeProtocol.DeviceState.MUTE))) }
            }
            voiceMemoWasMutedBefore = false
            _uiState.update { it.copy(isRecordingVoiceMemo = false) }
            publishActiveTelemetryOnQueue()
        }
        voiceMemoFinishRunnable = work
        bleHandler.postDelayed(work, 1000L)
    }

    private fun recordHighlightBookmarkOnQueue(source: String) {
        writer.protectCurrentOffsetForBookmark()
        val offsetSec = if (writer.hasOpenSegment) (writer.currentSegmentFrames * 1024.0) / max(sampleRate, 1) else null
        val bm = bookmarkStore.append(source, writer.activeFileName, offsetSec)
        val all = bookmarkStore.loadAll()
        val today = bookmarkStore.todayCount()
        appendLog("MARK", "重点时间戳已落盘 ($source) ts=${bm.ts} active=${bm.activeFile ?: "无"}")
        _uiState.update { it.copy(bookmarks = all, todayBookmarkCount = today) }
        syncToMacNow("新增重点同步", isManual = false)
    }

    private fun toggleMeetingFromButtonOnQueue(triggerName: String) {
        val nowMs = System.currentTimeMillis()
        if (nowMs - lastMeetingButtonToggleAtMs < MEETING_BUTTON_DEBOUNCE_MS) {
            appendLog("BTN", "已忽略 3 秒内重复会议按键触发（防误触）")
            return
        }
        lastMeetingButtonToggleAtMs = nowMs
        val source = if (triggerName == "双击") "button_double_press" else "button_hold"

        if (_uiState.value.activeMeeting == null) {
            startMeetingOnQueue(source)
            val timeText = SimpleDateFormat("HH:mm", Locale.US).format(Date(nowMs))
            postMeetingReceiptNotification(
                title = "会议已开始 · $timeText",
                body = "已自动切分上一段并锁定录音防误触。"
            )
        } else {
            val saved = endMeetingOnQueue(source)
            if (saved != null) {
                postMeetingReceiptNotification(
                    title = "会议已结束 · 有效 ${saved.formattedDuration}",
                    body = "时段 ${saved.formattedStartTime}–${saved.formattedEndTime}，已封存并同步。"
                )
            } else {
                postMeetingReceiptNotification(
                    title = "会议已取消 · 无有效录音",
                    body = "时间窗内无有效录音切片，已自动取消本次会议标记。"
                )
            }
        }
    }

    private fun postMeetingReceiptNotification(title: String, body: String) {
        try {
            val nm = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            val n = NotificationCompat.Builder(appContext, BeeRecorderApp.CHANNEL_MEETING)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentTitle(title)
                .setContentText(body)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .build()
            nm.notify(NOTIF_MEETING_RECEIPT_ID, n)
        } catch (_: Exception) {}
    }

    private fun executeDiscreteButtonAction(action: BeeButtonAction, triggerName: String) {
        appendLog("BTN", "机身$triggerName -> 执行：${action.title}")
        when (action) {
            BeeButtonAction.VOICE_MEMO -> Unit
            BeeButtonAction.TOGGLE_MEETING -> toggleMeetingFromButtonOnQueue(triggerName)
            BeeButtonAction.MARK_HIGHLIGHT -> recordHighlightBookmarkOnQueue(if (triggerName == "双击") "double_press" else "hold")
            BeeButtonAction.SPLIT_SEGMENT -> flushSegmentAndRefreshUI("机身${triggerName}切段")
            BeeButtonAction.TOGGLE_MUTE -> {
                if (!_uiState.value.isMeetingActivelyRecording) {
                    setDesiredRecordingOnQueue(!internalDesiredRecording, source = "机身$triggerName")
                }
            }
            BeeButtonAction.NONE -> Unit
        }
    }

    fun setRecordScheduleEnabled(enabled: Boolean) {
        bleHandler.post {
            internalRecordScheduleEnabled = enabled
            if (enabled) {
                internalNightSleepHandledWindowKey = ""
                prefs.edit()
                    .putBoolean(KEY_NIGHT_SLEEP_ENABLED, true)
                    .putString(KEY_NIGHT_SLEEP_HANDLED_WINDOW_KEY, "")
                    .apply()
                appendLog("SLEEP", "已开启按计划自动录音（${formatRecordWeekdaysSummary(internalRecordScheduleWeekdays)} ${formatRecordTimeRange(internalRecordScheduleStartMinute, internalRecordScheduleEndMinute)}）")
            } else {
                internalNightSleepActiveBySchedule = false
                internalNightSleepHandledWindowKey = ""
                prefs.edit()
                    .putBoolean(KEY_NIGHT_SLEEP_ENABLED, false)
                    .putBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, false)
                    .putString(KEY_NIGHT_SLEEP_HANDLED_WINDOW_KEY, "")
                    .apply()
                appendLog("SLEEP", "已关闭按计划自动录音")
            }
            _uiState.update {
                it.copy(
                    recordScheduleEnabled = enabled,
                    isInNightSleep = enabled && internalNightSleepActiveBySchedule && !internalDesiredRecording
                )
            }
            evaluateNightSleepScheduleOnQueue(System.currentTimeMillis())
        }
    }

    fun setRecordScheduleTime(startMinute: Int, endMinute: Int) {
        val s = startMinute.coerceIn(0, 1439)
        val e = endMinute.coerceIn(0, 1439)
        bleHandler.post {
            internalRecordScheduleStartMinute = s
            internalRecordScheduleEndMinute = e
            internalNightSleepHandledWindowKey = ""
            prefs.edit()
                .putInt(KEY_RECORD_SCHEDULE_START_MINUTE, s)
                .putInt(KEY_RECORD_SCHEDULE_END_MINUTE, e)
                .putString(KEY_NIGHT_SLEEP_HANDLED_WINDOW_KEY, "")
                .apply()
            appendLog("SLEEP", "更新录音时段 -> ${formatRecordTimeRange(s, e)}")
            _uiState.update { it.copy(recordScheduleStartMinute = s, recordScheduleEndMinute = e) }
            if (internalRecordScheduleEnabled) {
                evaluateNightSleepScheduleOnQueue(System.currentTimeMillis())
            }
        }
    }

    fun toggleRecordScheduleWeekday(isoWeekday: Int) {
        if (isoWeekday !in 1..7) return
        bleHandler.post {
            val next = internalRecordScheduleWeekdays.toMutableSet()
            if (next.contains(isoWeekday)) {
                next.remove(isoWeekday)
            } else {
                next.add(isoWeekday)
            }
            val frozen = next.toSet()
            internalRecordScheduleWeekdays = frozen
            internalNightSleepHandledWindowKey = ""
            prefs.edit()
                .putInt(KEY_NIGHT_SLEEP_RECORD_WEEKDAYS, bitmaskFromWeekdays(frozen))
                .putString(KEY_NIGHT_SLEEP_HANDLED_WINDOW_KEY, "")
                .apply()
            appendLog("SLEEP", "更新录音日 -> ${formatRecordWeekdaysSummary(frozen)}")
            _uiState.update { it.copy(recordScheduleWeekdays = frozen) }
            if (internalRecordScheduleEnabled) {
                evaluateNightSleepScheduleOnQueue(System.currentTimeMillis())
            }
        }
    }

    private fun isInsideRecordSchedule(nowMs: Long): Boolean {
        val start = internalRecordScheduleStartMinute
        val end = internalRecordScheduleEndMinute
        val days = internalRecordScheduleWeekdays
        if (days.isEmpty()) return false

        val cal = Calendar.getInstance().apply { timeInMillis = nowMs }
        val curMin = cal.get(Calendar.HOUR_OF_DAY) * 60 + cal.get(Calendar.MINUTE)
        val todayWd = isoWeekday(cal)

        return when {
            start == end -> days.contains(todayWd)
            start < end -> days.contains(todayWd) && curMin in start until end
            else -> {
                when {
                    curMin >= start -> days.contains(todayWd)
                    curMin < end -> {
                        val yest = (cal.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, -1) }
                        days.contains(isoWeekday(yest))
                    }
                    else -> false
                }
            }
        }
    }

    private fun activeNightSleepWindowKey(nowMs: Long): String? {
        if (isInsideRecordSchedule(nowMs)) return null

        val start = internalRecordScheduleStartMinute
        val end = internalRecordScheduleEndMinute
        val cal = Calendar.getInstance().apply { timeInMillis = nowMs }
        val curMin = cal.get(Calendar.HOUR_OF_DAY) * 60 + cal.get(Calendar.MINUTE)
        val dayFmt = SimpleDateFormat("yyyy-MM-dd", Locale.US)
        val todayStr = dayFmt.format(cal.time)
        val yest = (cal.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, -1) }
        val yestStr = dayFmt.format(yest.time)

        return when {
            start == end -> "dayoff:$todayStr"
            start < end -> when {
                curMin >= end -> "night:$todayStr@$end-$start"
                curMin < start -> "night:$yestStr@$end-$start"
                else -> "dayoff:$todayStr"
            }
            else -> when {
                curMin in end until start -> "night:$todayStr@$end-$start"
                curMin >= start -> "dayoff:$todayStr"
                else -> "dayoff:$yestStr"
            }
        }
    }

    private fun evaluateNightSleepScheduleOnQueue(nowMs: Long) {
        if (!internalRecordScheduleEnabled) {
            if (internalNightSleepActiveBySchedule) {
                internalNightSleepActiveBySchedule = false
                prefs.edit().putBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, false).apply()
                _uiState.update { it.copy(isInNightSleep = false) }
            }
            return
        }

        val windowKey = activeNightSleepWindowKey(nowMs)
        if (windowKey != null) {
            if (internalNightSleepHandledWindowKey != windowKey) {
                if (_uiState.value.isMeetingActivelyRecording || internalVoiceMemoActive) return
                internalNightSleepHandledWindowKey = windowKey
                prefs.edit().putString(KEY_NIGHT_SLEEP_HANDLED_WINDOW_KEY, windowKey).apply()

                if (internalDesiredRecording) {
                    internalNightSleepActiveBySchedule = true
                    prefs.edit().putBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, true).apply()
                    val isDayOff = windowKey.startsWith("dayoff:")
                    if (isDayOff) {
                        appendLog("SLEEP", "进入计划休眠（非录音日），切入硬件静音（不录音、不传流）")
                    } else {
                        appendLog("SLEEP", "进入计划休眠（当前不在录音时段 ${formatRecordTimeRange(internalRecordScheduleStartMinute, internalRecordScheduleEndMinute)}），切入硬件静音（不录音、不传流）")
                    }
                    setDesiredRecordingOnQueue(false, source = "计划休眠")
                    _uiState.update { it.copy(isInNightSleep = true) }
                } else if (internalNightSleepActiveBySchedule) {
                    _uiState.update { it.copy(isInNightSleep = true) }
                } else {
                    internalNightSleepActiveBySchedule = false
                    prefs.edit().putBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, false).apply()
                    _uiState.update { it.copy(isInNightSleep = false) }
                }
            }
        } else {
            if (internalNightSleepActiveBySchedule) {
                internalNightSleepActiveBySchedule = false
                prefs.edit().putBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, false).apply()
                _uiState.update { it.copy(isInNightSleep = false) }
                if (!internalDesiredRecording) {
                    appendLog("SLEEP", "进入录音计划时段，自动恢复录音")
                    setDesiredRecordingOnQueue(true, source = "录音计划恢复")
                }
            }
        }
    }

    private fun setDesiredRecordingOnQueue(next: Boolean, source: String) {
        internalDesiredRecording = next
        if (next && internalNightSleepActiveBySchedule) {
            internalNightSleepActiveBySchedule = false
            prefs.edit().putBoolean(KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE, false).apply()
        }
        prefs.edit().putBoolean(KEY_DESIRED_RECORDING, next).apply()
        val inNightSleep = internalRecordScheduleEnabled && internalNightSleepActiveBySchedule && !next
        _uiState.update { it.copy(desiredRecording = next, isInNightSleep = inNightSleep) }
        appendLog("CTRL", "$source 切换 -> ${if (next) "恢复录音" else "暂停静音"}")

        pendingMuteSealRunnable?.let { bleHandler.removeCallbacks(it) }
        pendingMuteSealRunnable = null

        val ctrl = controlChar
        if (gatt == null || ctrl == null) {
            if (!next) {
                reassembler.reset(warmupFrames = 0)
                writer.clearPreRollBuffer()
                flushSegmentAndRefreshUI("静音切段")
            }
            return
        }

        lastAppStateWriteAtMs = System.currentTimeMillis()
        val targetState = if (next) BeeProtocol.DeviceState.RECORDING else BeeProtocol.DeviceState.MUTE
        enqueueGattOp(GattOp.WriteChar(ctrl, BeeProtocol.reqSetDeviceState(targetState)))
        enqueueGattOp(GattOp.WriteChar(ctrl, BeeProtocol.reqGetDeviceState()))

        if (!next) {
            val fallback = Runnable {
                if (!internalDesiredRecording && !internalVoiceMemoActive) {
                    pendingMuteSealRunnable = null
                    reassembler.reset(warmupFrames = 0)
                    writer.clearPreRollBuffer()
                    flushSegmentAndRefreshUI("静音切段")
                }
            }
            pendingMuteSealRunnable = fallback
            bleHandler.postDelayed(fallback, 600L)
        }
    }

    // MARK: - Adaptive Watchdog & Maintenance (45s capturing / 10min muted)

    private fun runMaintenanceTick() {
        val nowMs = System.currentTimeMillis()
        evaluateNightSleepScheduleOnQueue(nowMs)
        if (internalVoiceMemoActive && voiceMemoStartedAtMs > 0L && (nowMs - voiceMemoStartedAtMs) >= 90_000L) {
            endVoiceMemoOnQueue("超时自动封存")
        }

        val (sealed, reason, discarded) = writer.tickMaintenance(internalSilenceSealSeconds, nowMs)
        if (sealed != null) {
            commitLiveWaveformForSealedFileOnQueue(sealed, writer.lastClosedKeptFraction)
            resetLiveWaveformAccumulatorOnQueue()
            val label = when (reason) {
                SegmentSealReason.SPEECH_SILENCE -> "人声安静封段"
                SegmentSealReason.STREAM_SILENCE -> "静音自动封段"
                SegmentSealReason.MAX_DURATION -> "10分钟自动封段"
                null -> "定时封段"
            }
            appendLog("FILE", "$label -> ${sealed.name}")
            publishActiveTelemetryOnQueue()
            upsertSegmentInCatalogAsync(sealed, syncReason = label)
        } else if (discarded != null) {
            resetLiveWaveformAccumulatorOnQueue()
            publishActiveTelemetryOnQueue()
            removeSegmentFromCatalogAsync(discarded)
        }

        if (gatt == null || handshakeStep != HandshakeStep.READY) {
            pendingHeartbeatSentAtMs = null
            return
        }

        val sentAt = pendingHeartbeatSentAtMs
        if (sentAt != null) {
            if (lastBLEActivityAtMs > sentAt) {
                pendingHeartbeatSentAtMs = null
            } else if (nowMs - sentAt >= 12_000L) {
                pendingHeartbeatSentAtMs = null
                internalWatchdogs++
                _uiState.update { it.copy(watchdogRecoveryCount = internalWatchdogs) }
                appendLog("WATCHDOG", "检测到蓝牙假死超时 (#$internalWatchdogs)，主动断开并触发重连")
                flushSegmentAndRefreshUI("假死自愈重连")
                closeGatt()
                if (internalAutoReconnect && savedAddress != null) {
                    bleHandler.postDelayed({ connectToSavedAddress("假死自愈重连") }, 1200L)
                }
                return
            }
        } else {
            val isCapturing = internalDesiredRecording || internalVoiceMemoActive
            val probeIntervalMs = if (isCapturing) 45_000L else 600_000L
            val batteryIntervalMs = when {
                internalIsCharging -> 60_000L
                isCapturing -> 600_000L
                else -> null
            }
            val needBatteryNow = batteryIntervalMs != null && (nowMs - lastBatteryPollAtMs >= batteryIntervalMs)
            if (nowMs - lastBLEActivityAtMs >= probeIntervalMs) {
                sendHealthProbe(includeBattery = needBatteryNow, reason = "定时心跳探活")
            } else if (needBatteryNow) {
                sendBatteryQuery()
            }
        }
    }

    private fun sendHealthProbe(includeBattery: Boolean, reason: String) {
        val ctrl = controlChar ?: return
        if (gatt == null) return
        pendingHeartbeatSentAtMs = System.currentTimeMillis()
        if (includeBattery) {
            sendBatteryQuery()
            bleHandler.postDelayed({
                val c = controlChar ?: return@postDelayed
                if (gatt != null) enqueueGattOp(GattOp.WriteChar(c, BeeProtocol.reqGetDeviceState()))
            }, 250L)
        } else {
            enqueueGattOp(GattOp.WriteChar(ctrl, BeeProtocol.reqGetDeviceState()))
        }
        if (reason != "定时心跳探活") appendLog("PING", reason)
    }

    private fun sendBatteryQuery() {
        val ctrl = controlChar ?: return
        if (gatt == null) return
        lastBatteryPollAtMs = System.currentTimeMillis()
        enqueueGattOp(GattOp.WriteChar(ctrl, BeeProtocol.reqGetBatteryAndChargeState()))
    }

    private fun applyBatteryReading(reading: BeeProtocol.BatteryReading) {
        reading.isCharging?.let { internalIsCharging = it }
        val pctChanged = lastLoggedBatteryPercent != reading.percentage
        val chgChanged = reading.isCharging != null && lastLoggedCharging != reading.isCharging
        val mvChanged = reading.millivolts?.let { mv ->
            val prev = lastLoggedBatteryMv
            prev == null || kotlin.math.abs(mv - prev) >= 10
        } ?: false
        if (forceLogNextBatteryReading || pctChanged || chgChanged || mvChanged) {
            forceLogNextBatteryReading = false
            lastLoggedBatteryPercent = reading.percentage
            reading.millivolts?.let { lastLoggedBatteryMv = it }
            reading.isCharging?.let { lastLoggedCharging = it }
            val mvText = reading.millivolts?.let { "${it}mV" } ?: "direct%"
            val chgText = reading.isCharging?.let { if (it) "充电中" else "未充电" } ?: "未知"
            appendLog("BAT", "电量 ${reading.percentage}% ($mvText, $chgText, raw=${reading.rawHex})")
        }
        _uiState.update {
            it.copy(
                batteryPercent = reading.percentage,
                batteryMillivolts = reading.millivolts ?: it.batteryMillivolts,
                isCharging = reading.isCharging ?: it.isCharging
            )
        }
        onServiceNotificationUpdate?.invoke()
    }

    // MARK: - Disconnect Notification

    private fun scheduleDisconnectAlertIfNeeded() {
        cancelDisconnectAlert()
        val mins = internalDisconnectAlertMinutes
        if (mins <= 0 || !internalAutoReconnect) return
        val r = Runnable {
            val nm = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return@Runnable
            val n = NotificationCompat.Builder(appContext, BeeRecorderApp.CHANNEL_ALERTS)
                .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle("Bee Frontier 已断开连接")
                .setContentText("超过 $mins 分钟未能自动重连，请检查设备电量或打开 Bee 查看。")
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .build()
            nm.notify(NOTIF_DISCONNECT_ID, n)
        }
        disconnectAlertRunnable = r
        bleHandler.postDelayed(r, mins * 60_000L)
        appendLog("ALERT", "已预约断连提醒（若 $mins 分钟内未重连则推送）")
    }

    private fun cancelDisconnectAlert() {
        disconnectAlertRunnable?.let { bleHandler.removeCallbacks(it) }
        disconnectAlertRunnable = null
        val nm = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        nm?.cancel(NOTIF_DISCONNECT_ID)
    }

    // MARK: - Off-BLE-Thread Segment Catalog & Logging

    private fun flushSegmentAndRefreshUI(reason: String) {
        val prev = writer.activeFile
        val finished = writer.closeCurrentSegment()
        finished?.let { commitLiveWaveformForSealedFileOnQueue(it, writer.lastClosedKeptFraction) }
        resetLiveWaveformAccumulatorOnQueue()
        preOpenFrameSubDbs.clear()
        publishActiveTelemetryOnQueue()
        if (finished != null) {
            appendLog("FILE", "封存音频分段 ($reason) -> ${finished.name}")
            upsertSegmentInCatalogAsync(finished, syncReason = reason)
        } else if (prev != null) {
            removeSegmentFromCatalogAsync(prev)
        }
    }

    private fun publishActiveTelemetryOnQueue() {
        val activeName = writer.activeFileName
        val frames = writer.currentSegmentFrames
        val bytes = writer.currentSegmentBytes
        _uiState.update { it.copy(activeRecordingFileName = activeName) }
        _telemetry.update {
            it.copy(
                activeSegmentName = activeName ?: "等待语音帧",
                currentSegmentFrames = if (activeName == null) 0 else frames,
                currentSegmentBytes = if (activeName == null) 0L else bytes,
                liveWaveformBars = if (activeName == null) emptyList() else it.liveWaveformBars
            )
        }
    }

    private fun scheduleFullSegmentRescan(syncReasonAfterScan: String?) {
        val root = writer.recordingsRoot
        val activeName = writer.activeFileName
        ioExecutor.execute {
            val scanned = RecordingSegmentWriter.scanSegmentsOnDisk(root, activeName)
            cachedSegmentsByFileName.clear()
            for (s in scanned) cachedSegmentsByFileName[s.fileName] = s
            val deduped = cachedSegmentsByFileName.values.sortedByDescending { it.createdAtMs }
            _uiState.update { it.copy(segments = deduped) }
            val trashedItems = refreshTrashOnIO()
            val cleanedMeetings = reconcileFinishedMeetingsOnIO(deduped, trashedItems)
            meetingStore.pruneTrashedMeetings(trashedItems, deduped)
            AudioWaveformCache.prewarm(deduped, excludingActiveFileName = activeName)
            val finalReason = syncReasonAfterScan ?: if (cleanedMeetings) "清理空会议同步" else null
            if (finalReason != null) {
                macSync.syncNow(
                    segments = deduped,
                    excludingActiveFileName = activeName,
                    bookmarksFile = bookmarkStore.file,
                    meetingsFile = meetingStore.file,
                    reason = finalReason,
                    isManual = false
                )
            }
        }
    }

    private fun upsertSegmentInCatalogAsync(file: File, syncReason: String?) {
        val activeName = writer.activeFileName
        ioExecutor.execute {
            val seg = RecordingSegmentWriter.buildSegment(file)
            if (seg != null && (seg.fileSizeBytes > 0L || seg.fileName == activeName)) {
                cachedSegmentsByFileName[file.name] = seg
            } else {
                cachedSegmentsByFileName.remove(file.name)
            }
            val list = cachedSegmentsByFileName.values.sortedByDescending { it.createdAtMs }
            _uiState.update { it.copy(segments = list) }
            if (syncReason != null) {
                macSync.syncNow(
                    segments = list,
                    excludingActiveFileName = activeName,
                    bookmarksFile = bookmarkStore.file,
                    meetingsFile = meetingStore.file,
                    reason = syncReason,
                    isManual = false
                )
            }
        }
    }

    private fun removeSegmentFromCatalogAsync(file: File) {
        ioExecutor.execute {
            cachedSegmentsByFileName.remove(file.name)
            val list = cachedSegmentsByFileName.values.sortedByDescending { it.createdAtMs }
            _uiState.update { it.copy(segments = list) }
        }
    }

    private fun refreshTrashAsync() {
        ioExecutor.execute { refreshTrashOnIO() }
    }

    private fun refreshTrashOnIO(): List<TrashedSegment> {
        val items = RecordingSegmentWriter.scanTrashedSegmentsOnDisk(writer.trashRoot)
        _uiState.update { it.copy(trashedSegments = items) }
        return items
    }

    private fun reconcileFinishedMeetingsOnIO(
        activeSegments: List<RecordedSegment>,
        trashedSegments: List<TrashedSegment>
    ): Boolean {
        val current = meetingStore.loadAll()
        if (current.isEmpty()) return false
        val toTrash = HashSet<String>()
        val toDelete = HashSet<String>()
        for (m in current) {
            if (activeSegments.any { m.overlaps(it) }) continue
            if (trashedSegments.any { m.overlaps(it) }) toTrash.add(m.id) else toDelete.add(m.id)
        }
        if (toTrash.isEmpty() && toDelete.isEmpty()) return false
        val moved = meetingStore.moveToTrash(toTrash)
        val purged = meetingStore.delete(toDelete)
        val updated = meetingStore.loadAll()
        _uiState.update { it.copy(meetings = updated) }
        bleHandler.post {
            for (m in moved) appendLog("MEET", "会议无剩余切片，已随切片移入回收站 -> ${m.formattedStartTime}-${m.formattedEndTime}")
            for (m in purged) appendLog("MEET", "已自动清理无录音空会议 -> ${m.formattedStartTime}-${m.formattedEndTime}")
        }
        return true
    }

    private fun updatePhase(phase: ConnectionPhase) {
        _uiState.update { it.copy(phase = phase) }
        onServiceNotificationUpdate?.invoke()
    }

    private fun appendLog(level: String, message: String) {
        val entry = LogEntry(level = level, message = message)
        val line = "[${entry.formattedTime}] [$level] $message\n"
        try {
            eventLogFile.appendText(line, Charsets.UTF_8)
        } catch (_: Exception) {}
        _logs.update { current ->
            (listOf(entry) + current).take(150)
        }
    }

    companion object {
        private const val KEY_DEVICE_ADDRESS = "bee.deviceAddress"
        private const val KEY_SESSION_NONCE_HEX = "bee.sessionNonceHex"
        private const val KEY_DESIRED_RECORDING = "bee.desiredRecording"
        private const val KEY_AUTO_RECONNECT = "bee.autoReconnect"
        private const val KEY_SINGLE_PRESS_MUTE = "bee.action.singlePressMute"
        private const val KEY_DOUBLE_PRESS_ACTION = "bee.action.doublePress"
        private const val KEY_HOLD_ACTION = "bee.action.hold"
        private const val KEY_SILENCE_SEAL_SECONDS = "bee.silenceSealSeconds"
        private const val KEY_DISCONNECT_ALERT_MINUTES = "bee.disconnectAlertMinutes"
        private const val KEY_NIGHT_SLEEP_ENABLED = "bee.nightSleep.enabled"
        private const val KEY_LEGACY_NIGHT_SLEEP_START_MINUTE = "bee.nightSleep.startMinute"
        private const val KEY_LEGACY_NIGHT_SLEEP_END_MINUTE = "bee.nightSleep.endMinute"
        private const val KEY_RECORD_SCHEDULE_START_MINUTE = "bee.recordSchedule.startMinute"
        private const val KEY_RECORD_SCHEDULE_END_MINUTE = "bee.recordSchedule.endMinute"
        private const val KEY_NIGHT_SLEEP_RECORD_WEEKDAYS = "bee.nightSleep.recordWeekdays"
        private const val KEY_NIGHT_SLEEP_ACTIVE_BY_SCHEDULE = "bee.nightSleep.activeBySchedule"
        private const val KEY_NIGHT_SLEEP_HANDLED_WINDOW_KEY = "bee.nightSleep.handledWindowKey"
        private const val KEY_MAC_MANUAL_HOST = "bee.macSyncManualHost"
        private const val KEY_ACTIVE_MEETING = "bee.activeMeetingDraft"
        private const val NOTIF_DISCONNECT_ID = 2002
        private const val NOTIF_MEETING_RECEIPT_ID = 2003
        private const val MEETING_BUTTON_DEBOUNCE_MS = 3_000L

        fun formatMinuteOfDay(minute: Int): String {
            val clamped = ((minute % 1440) + 1440) % 1440
            return String.format(Locale.US, "%02d:%02d", clamped / 60, clamped % 60)
        }

        fun isoWeekday(cal: Calendar): Int {
            val dow = cal.get(Calendar.DAY_OF_WEEK)
            return if (dow == Calendar.SUNDAY) 7 else dow - 1 // 1=Mon ... 7=Sun
        }

        fun weekdayShortName(isoWeekday: Int): String = when (isoWeekday) {
            1 -> "一"
            2 -> "二"
            3 -> "三"
            4 -> "四"
            5 -> "五"
            6 -> "六"
            7 -> "日"
            else -> ""
        }

        fun weekdaysFromBitmask(mask: Int): Set<Int> {
            val result = mutableSetOf<Int>()
            for (day in 1..7) {
                if ((mask and (1 shl (day - 1))) != 0) result.add(day)
            }
            return result
        }

        fun bitmaskFromWeekdays(days: Set<Int>): Int {
            var mask = 0
            for (day in 1..7) {
                if (days.contains(day)) mask = mask or (1 shl (day - 1))
            }
            return mask
        }

        fun formatRecordWeekdaysSummary(days: Set<Int>): String {
            val valid = days.filter { it in 1..7 }.toSet()
            if (valid.size == 7) return "每天"
            if (valid == setOf(1, 2, 3, 4, 5)) return "工作日"
            if (valid == setOf(6, 7)) return "周末"
            if (valid.isEmpty()) return "未选（全休眠）"
            return "周" + valid.sorted().joinToString("、") { weekdayShortName(it) }
        }

        fun formatRecordTimeRange(startMinute: Int, endMinute: Int): String {
            if (startMinute == endMinute) return "全天 24 小时"
            if (startMinute > endMinute && endMinute > 0) {
                return "${formatMinuteOfDay(startMinute)}–次日 ${formatMinuteOfDay(endMinute)}"
            }
            return "${formatMinuteOfDay(startMinute)}–${formatMinuteOfDay(endMinute)}"
        }

        fun recordScheduleSleepStatusLabel(
            startMinute: Int,
            endMinute: Int,
            recordWeekdays: Set<Int>,
            nowMs: Long = System.currentTimeMillis()
        ): String {
            val valid = recordWeekdays.filter { it in 1..7 }.toSet()
            if (valid.isEmpty()) return "计划休眠 · 未选录音日"

            val nowCal = Calendar.getInstance().apply { timeInMillis = nowMs }
            val curMin = nowCal.get(Calendar.HOUR_OF_DAY) * 60 + nowCal.get(Calendar.MINUTE)
            val baseCal = Calendar.getInstance().apply {
                timeInMillis = nowMs
                set(Calendar.HOUR_OF_DAY, 0)
                set(Calendar.MINUTE, 0)
                set(Calendar.SECOND, 0)
                set(Calendar.MILLISECOND, 0)
            }
            val wakeMin = if (startMinute == endMinute) 0 else startMinute

            for (dayOffset in 0..7) {
                val targetCal = (baseCal.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, dayOffset) }
                val wd = isoWeekday(targetCal)
                if (!valid.contains(wd)) continue
                if (dayOffset == 0 && wakeMin <= curMin) continue

                val timeStr = formatMinuteOfDay(wakeMin)
                val withinNext24Hours = (dayOffset == 0) || (dayOffset == 1 && wakeMin <= curMin)
                return if (withinNext24Hours) {
                    "计划休眠 · $timeStr 恢复"
                } else {
                    "计划休眠 · 周${weekdayShortName(wd)} $timeStr 恢复"
                }
            }
            return "计划休眠中"
        }

        @Volatile
        private var instance: BeeBLEManager? = null

        fun getInstance(context: Context): BeeBLEManager {
            return instance ?: synchronized(this) {
                instance ?: BeeBLEManager(context.applicationContext).also { instance = it }
            }
        }
    }
}
